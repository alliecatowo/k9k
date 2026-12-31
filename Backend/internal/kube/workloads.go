package kube

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/fields"
	"k8s.io/apimachinery/pkg/util/rand"
	"k8s.io/client-go/kubernetes"
)

const (
	maxManualCronJobNamePrefix = 40
	rolloutHistoryPageSize     = 100
	maxRolloutHistoryScan      = 500
	maxRolloutHistoryItems     = 128
)

// RolloutHistory returns bounded, metadata-only controller history. It starts
// by reading and UID-verifying the exact workload the inspector selected, then
// lists only its Kubernetes-owned revision objects filtered by selector.
func (c *Cluster) RolloutHistory(ctx context.Context, request api.RolloutHistoryRequest) (api.RolloutHistory, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.RolloutHistory{}, api.ErrNoActiveContext
	}
	switch request.Resource {
	case "deployments":
		deployment, err := typed.AppsV1().Deployments(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "deployments",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(deployment.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		return c.deploymentRolloutHistory(ctx, typed, deployment)
	case "replicasets":
		replicaSet, err := typed.AppsV1().ReplicaSets(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "replicasets",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(replicaSet.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		owner, ok := rolloutControllerOwner(replicaSet.OwnerReferences, "Deployment")
		if !ok {
			return api.RolloutHistory{}, fmt.Errorf("ReplicaSet %s/%s is not controlled by a Deployment", request.Namespace, request.Name)
		}
		deployment, err := typed.AppsV1().Deployments(request.Namespace).Get(ctx, owner.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "deployments",
				Namespace: request.Namespace, Name: owner.Name, Err: err,
			}
		}
		if string(deployment.UID) != string(owner.UID) {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		return c.deploymentRolloutHistory(ctx, typed, deployment)
	case "statefulsets":
		workload, err := typed.AppsV1().StatefulSets(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "statefulsets",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(workload.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		return c.controllerRevisionHistory(ctx, typed, "StatefulSet", workload.Name, workload.Namespace, string(workload.UID), workload.Spec.Selector, workload.Status.CurrentRevision, workload.Status.UpdateRevision)
	case "daemonsets":
		workload, err := typed.AppsV1().DaemonSets(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "daemonsets",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(workload.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		return c.controllerRevisionHistory(ctx, typed, "DaemonSet", workload.Name, workload.Namespace, string(workload.UID), workload.Spec.Selector, "", "")
	default:
		return api.RolloutHistory{}, fmt.Errorf("rollout history is unsupported for %q", request.Resource)
	}
}

func selectorString(labelSelector *metav1.LabelSelector) string {
	if labelSelector == nil {
		return ""
	}
	sel, err := metav1.LabelSelectorAsSelector(labelSelector)
	if err != nil {
		return ""
	}
	return sel.String()
}

func (c *Cluster) deploymentRolloutHistory(ctx context.Context, typed kubernetes.Interface, deployment *appsv1.Deployment) (api.RolloutHistory, error) {
	history := api.RolloutHistory{
		WorkloadKind: "Deployment", WorkloadName: deployment.Name, Namespace: deployment.Namespace,
		CurrentRevision: deployment.Annotations["deployment.kubernetes.io/revision"], Revisions: []api.RolloutRevision{},
	}
	labelSel := selectorString(deployment.Spec.Selector)
	continueToken := ""
	scanned := 0
	for scanned < maxRolloutHistoryScan && len(history.Revisions) < maxRolloutHistoryItems {
		limit := int64(rolloutHistoryPageSize)
		if remaining := maxRolloutHistoryScan - scanned; remaining < rolloutHistoryPageSize {
			limit = int64(remaining)
		}
		list, err := typed.AppsV1().ReplicaSets(deployment.Namespace).List(ctx, metav1.ListOptions{LabelSelector: labelSel, Limit: limit, Continue: continueToken})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "list", Group: "apps", Version: "v1", Resource: "replicasets",
				Namespace: deployment.Namespace, Name: "", Err: err,
			}
		}
		scanned += len(list.Items)
		for index := range list.Items {
			item := &list.Items[index]
			owner, controlled := rolloutControllerOwner(item.OwnerReferences, "Deployment")
			if !controlled || owner.Name != deployment.Name || owner.UID != deployment.UID {
				continue
			}
			revision := item.Annotations["deployment.kubernetes.io/revision"]
			active := item.Status.Replicas > 0 || (item.Spec.Replicas != nil && *item.Spec.Replicas > 0)
			isCurrent := revision != "" && revision == history.CurrentRevision
			status := "Inactive"
			if active {
				status = "Active"
			}
			history.Revisions = append(history.Revisions, api.RolloutRevision{
				Kind: "ReplicaSet", Name: item.Name, UID: string(item.UID), Revision: revision,
				CreatedAt: item.CreationTimestamp.Time, Age: api.HumanDuration(item.CreationTimestamp.Time), Status: status, Active: active,
				RollbackEligible: !active && !isCurrent && len(item.Spec.Template.Spec.Containers) > 0,
			})
			if len(history.Revisions) >= maxRolloutHistoryItems {
				history.Truncated = true
				break
			}
		}
		continueToken = list.Continue
		if continueToken == "" {
			break
		}
	}
	if continueToken != "" {
		history.Truncated = true
	}
	sortRolloutRevisions(history.Revisions)
	return history, nil
}

func (c *Cluster) controllerRevisionHistory(ctx context.Context, typed kubernetes.Interface, kind, name, namespace, uid string, selector *metav1.LabelSelector, current, updated string) (api.RolloutHistory, error) {
	history := api.RolloutHistory{WorkloadKind: kind, WorkloadName: name, Namespace: namespace, CurrentRevision: current, UpdatedRevision: updated, Revisions: []api.RolloutRevision{}}
	labelSel := selectorString(selector)
	continueToken := ""
	scanned := 0
	for scanned < maxRolloutHistoryScan && len(history.Revisions) < maxRolloutHistoryItems {
		limit := int64(rolloutHistoryPageSize)
		if remaining := maxRolloutHistoryScan - scanned; remaining < rolloutHistoryPageSize {
			limit = int64(remaining)
		}
		list, err := typed.AppsV1().ControllerRevisions(namespace).List(ctx, metav1.ListOptions{LabelSelector: labelSel, Limit: limit, Continue: continueToken})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "list", Group: "apps", Version: "v1", Resource: "controllerrevisions",
				Namespace: namespace, Name: "", Err: err,
			}
		}
		scanned += len(list.Items)
		for index := range list.Items {
			item := &list.Items[index]
			owner, controlled := rolloutControllerOwner(item.OwnerReferences, kind)
			if !controlled || owner.Name != name || string(owner.UID) != uid {
				continue
			}
			active := item.Name == current || item.Name == updated
			status := "Historical"
			if item.Name == current {
				status = "Current"
			} else if item.Name == updated {
				status = "Updating"
			}
			history.Revisions = append(history.Revisions, api.RolloutRevision{
				Kind: "ControllerRevision", Name: item.Name, UID: string(item.UID), Revision: strconv.FormatInt(item.Revision, 10),
				CreatedAt: item.CreationTimestamp.Time, Age: api.HumanDuration(item.CreationTimestamp.Time), Status: status, Active: active,
			})
			if len(history.Revisions) >= maxRolloutHistoryItems {
				history.Truncated = true
				break
			}
		}
		continueToken = list.Continue
		if continueToken == "" {
			break
		}
	}
	if continueToken != "" {
		history.Truncated = true
	}
	sortRolloutRevisions(history.Revisions)
	return history, nil
}

func sortRolloutRevisions(revisions []api.RolloutRevision) {
	sort.SliceStable(revisions, func(i, j int) bool {
		left, right := rolloutRevisionNumber(revisions[i].Revision), rolloutRevisionNumber(revisions[j].Revision)
		if left != right {
			return left > right
		}
		return revisions[i].CreatedAt.After(revisions[j].CreatedAt)
	})
}

func rolloutControllerOwner(owners []metav1.OwnerReference, kind string) (metav1.OwnerReference, bool) {
	for _, owner := range owners {
		if owner.Controller != nil && *owner.Controller && owner.APIVersion == "apps/v1" && owner.Kind == kind {
			return owner, true
		}
	}
	return metav1.OwnerReference{}, false
}

func rolloutRevisionNumber(value string) int64 {
	revision, err := strconv.ParseInt(strings.TrimSpace(value), 10, 64)
	if err != nil {
		return -1
	}
	return revision
}

// DrainNode performs Kubernetes-native eviction for ordinary Pods on a cordoned node.
func (c *Cluster) DrainNode(ctx context.Context, request api.NodeDrainRequest) (api.NodeDrainResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.NodeDrainResult{}, api.ErrNoActiveContext
	}
	node, err := typed.CoreV1().Nodes().Get(ctx, request.Node, metav1.GetOptions{})
	if err != nil {
		return api.NodeDrainResult{}, err
	}
	if !node.Spec.Unschedulable {
		return api.NodeDrainResult{}, fmt.Errorf("node %q must be cordoned before draining", request.Node)
	}
	result := api.NodeDrainResult{
		Node: request.Node, Evicted: []api.NodeDrainPod{}, Skipped: []api.NodeDrainPod{}, Blocked: []api.NodeDrainPod{}, Failures: []api.NodeDrainPod{},
	}
	fieldSel := fields.OneTermEqualSelector("spec.nodeName", request.Node).String()
	pods, err := typed.CoreV1().Pods("").List(ctx, metav1.ListOptions{FieldSelector: fieldSel})
	if err != nil {
		return api.NodeDrainResult{}, err
	}
	for _, pod := range pods.Items {
		entry := api.NodeDrainPod{Namespace: pod.Namespace, Name: pod.Name}
		if !pod.DeletionTimestamp.IsZero() {
			entry.Reason = "already terminating"
			result.Skipped = append(result.Skipped, entry)
			continue
		}
		if pod.Status.Phase == corev1.PodSucceeded || pod.Status.Phase == corev1.PodFailed {
			entry.Reason = "completed pod"
			result.Skipped = append(result.Skipped, entry)
			continue
		}
		if pod.Annotations[corev1.MirrorPodAnnotationKey] != "" {
			entry.Reason = "mirror Pod managed by the node"
			result.Blocked = append(result.Blocked, entry)
			continue
		}
		if isDaemonSetPod(&pod) {
			entry.Reason = "DaemonSet Pod left running"
			if request.IgnoreDaemonSets {
				result.Skipped = append(result.Skipped, entry)
			} else {
				result.Blocked = append(result.Blocked, entry)
			}
			continue
		}
		if !hasController(&pod) && !request.Force {
			entry.Reason = "no controller will recreate this Pod; evicting it deletes it permanently (force required)"
			result.Blocked = append(result.Blocked, entry)
			continue
		}
		if podUsesEmptyDir(&pod) && !request.DeleteEmptyDirData {
			entry.Reason = "uses emptyDir data; enable deletion explicitly to evict"
			result.Blocked = append(result.Blocked, entry)
			continue
		}
		if err := typed.PolicyV1().Evictions(pod.Namespace).Evict(ctx, &policyv1.Eviction{ObjectMeta: metav1.ObjectMeta{Name: pod.Name, Namespace: pod.Namespace}}); err != nil {
			entry.Reason = protocol.SanitizeErrorMessage(err.Error())
			result.Failures = append(result.Failures, entry)
			continue
		}
		entry.Reason = "eviction accepted"
		result.Evicted = append(result.Evicted, entry)
	}
	return result, nil
}

func (c *Cluster) ResolveNodeShell(ctx context.Context, node, namespace, daemonSetName, container string) (api.NodeShellTarget, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.NodeShellTarget{}, api.ErrNoActiveContext
	}

	daemonSet, err := typed.AppsV1().DaemonSets(namespace).Get(ctx, daemonSetName, metav1.GetOptions{})
	if err != nil {
		return api.NodeShellTarget{}, err
	}
	if daemonSet.Spec.Selector == nil {
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has no pod selector", namespace, daemonSetName)
	}
	selector, err := metav1.LabelSelectorAsSelector(daemonSet.Spec.Selector)
	if err != nil {
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has an invalid pod selector: %w", namespace, daemonSetName, err)
	}
	pods, err := typed.CoreV1().Pods(namespace).List(ctx, metav1.ListOptions{LabelSelector: selector.String()})
	if err != nil {
		return api.NodeShellTarget{}, err
	}

	var matches []corev1.Pod
	for _, pod := range pods.Items {
		if pod.Spec.NodeName != node || pod.DeletionTimestamp != nil || pod.Status.Phase != corev1.PodRunning {
			continue
		}
		if !isOwnedByDaemonSet(&pod, daemonSet) || !podHasRegularContainer(&pod, container) {
			continue
		}
		matches = append(matches, pod)
	}
	if len(matches) == 0 {
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has no running Pod with container %q on node %q", namespace, daemonSetName, container, node)
	}
	if len(matches) != 1 {
		names := make([]string, 0, len(matches))
		for _, pod := range matches {
			names = append(names, pod.Name)
		}
		sort.Strings(names)
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has %d matching Pods on node %q (%s); refuse to guess a shell target", namespace, daemonSetName, len(matches), node, strings.Join(names, ", "))
	}

	return api.NodeShellTarget{Node: node, Namespace: namespace, DaemonSet: daemonSetName, Pod: matches[0].Name, Container: container}, nil
}

func isOwnedByDaemonSet(pod *corev1.Pod, daemonSet *appsv1.DaemonSet) bool {
	for _, owner := range pod.OwnerReferences {
		if owner.Controller != nil && *owner.Controller && owner.APIVersion == "apps/v1" && owner.Kind == "DaemonSet" && owner.Name == daemonSet.Name && owner.UID == daemonSet.UID {
			return true
		}
	}
	return false
}

func podHasRegularContainer(pod *corev1.Pod, container string) bool {
	for _, candidate := range pod.Spec.Containers {
		if candidate.Name == container {
			return true
		}
	}
	return false
}

func (c *Cluster) DebugPod(ctx context.Context, request api.PodDebugRequest) (api.PodDebugResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.PodDebugResult{}, api.ErrNoActiveContext
	}
	pod, err := typed.CoreV1().Pods(request.Namespace).Get(ctx, request.Pod, metav1.GetOptions{})
	if err != nil {
		return api.PodDebugResult{}, err
	}
	name := fmt.Sprintf("k9k-debug-%d-%s", time.Now().UnixNano(), rand.String(4))
	if len(name) > 63 {
		name = name[:63]
	}
	name = strings.TrimRight(name, "-")
	container := corev1.EphemeralContainer{
		EphemeralContainerCommon: corev1.EphemeralContainerCommon{
			Name: name, Image: request.Image, Command: append([]string(nil), request.Command...),
			Stdin: true, TTY: true, ImagePullPolicy: corev1.PullIfNotPresent,
		},
		TargetContainerName: request.TargetContainer,
	}
	pod.Spec.EphemeralContainers = append(pod.Spec.EphemeralContainers, container)
	if _, err := typed.CoreV1().Pods(request.Namespace).UpdateEphemeralContainers(ctx, request.Pod, pod, metav1.UpdateOptions{}); err != nil {
		return api.PodDebugResult{}, err
	}
	return api.PodDebugResult{Namespace: request.Namespace, Pod: request.Pod, Container: name, Image: request.Image}, nil
}

// TriggerCronJob creates one Job from the live CronJob template (adapted from
// `.vendor/k9s/internal/dao/cronjob.go`, Apache-2.0).
func (c *Cluster) TriggerCronJob(ctx context.Context, request api.CronJobTriggerRequest) (api.CronJobTriggerResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.CronJobTriggerResult{}, api.ErrNoActiveContext
	}
	cronJob, err := typed.BatchV1().CronJobs(request.Namespace).Get(ctx, request.CronJob, metav1.GetOptions{})
	if err != nil {
		return api.CronJobTriggerResult{}, err
	}
	prefix := cronJob.Name
	if len(prefix) > maxManualCronJobNamePrefix {
		prefix = prefix[:maxManualCronJobNamePrefix]
	}
	prefix = strings.TrimRight(prefix, ".-")
	if prefix == "" {
		prefix = "job"
	}
	controller := true
	job := &batchv1.Job{
		ObjectMeta: metav1.ObjectMeta{
			Name:        prefix + "-manual-" + rand.String(5),
			Namespace:   request.Namespace,
			Labels:      cloneStringMap(cronJob.Spec.JobTemplate.Labels),
			Annotations: cloneStringMap(cronJob.Spec.JobTemplate.Annotations),
			OwnerReferences: []metav1.OwnerReference{{
				APIVersion: "batch/v1", Kind: "CronJob", Name: cronJob.Name, UID: cronJob.UID,
				Controller: &controller, BlockOwnerDeletion: &controller,
			}},
		},
		Spec: *cronJob.Spec.JobTemplate.Spec.DeepCopy(),
	}
	created, err := typed.BatchV1().Jobs(request.Namespace).Create(ctx, job, metav1.CreateOptions{})
	if err != nil {
		return api.CronJobTriggerResult{}, err
	}
	return api.CronJobTriggerResult{Namespace: request.Namespace, CronJob: cronJob.Name, Job: created.Name}, nil
}

// RollbackDeployment updates the owning Deployment's PodTemplateSpec from an
// inactive, UID-verified historical ReplicaSet, stripping pod-template-hash so
// Kubernetes computes a fresh revision hash cleanly.
func (c *Cluster) RollbackDeployment(ctx context.Context, request api.DeploymentRollbackRequest) (api.DeploymentRollbackResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.DeploymentRollbackResult{}, api.ErrNoActiveContext
	}
	replicaSet, err := typed.AppsV1().ReplicaSets(request.Namespace).Get(ctx, request.ReplicaSet, metav1.GetOptions{})
	if err != nil {
		return api.DeploymentRollbackResult{}, &api.ResourceActionError{
			Verb: "get", Group: "apps", Version: "v1", Resource: "replicasets",
			Namespace: request.Namespace, Name: request.ReplicaSet, Err: err,
		}
	}
	if string(replicaSet.UID) != request.ExpectedRSUID {
		return api.DeploymentRollbackResult{}, fmt.Errorf("%w: ReplicaSet %q no longer matches the selected revision", api.ErrManifestIdentityMismatch, request.ReplicaSet)
	}
	if replicaSet.Status.Replicas != 0 || (replicaSet.Spec.Replicas != nil && *replicaSet.Spec.Replicas != 0) {
		return api.DeploymentRollbackResult{}, fmt.Errorf("cannot roll back active ReplicaSet %q", request.ReplicaSet)
	}
	owner, err := deploymentOwner(replicaSet)
	if err != nil {
		return api.DeploymentRollbackResult{}, err
	}
	deployment, err := typed.AppsV1().Deployments(request.Namespace).Get(ctx, owner.Name, metav1.GetOptions{})
	if err != nil {
		return api.DeploymentRollbackResult{}, &api.ResourceActionError{
			Verb: "get", Group: "apps", Version: "v1", Resource: "deployments",
			Namespace: request.Namespace, Name: owner.Name, Err: err,
		}
	}
	if deployment.UID != owner.UID {
		return api.DeploymentRollbackResult{}, fmt.Errorf("%w: Deployment %q no longer matches ReplicaSet owner UID", api.ErrManifestIdentityMismatch, owner.Name)
	}
	if revision := replicaSet.Annotations["deployment.kubernetes.io/revision"]; revision != "" && revision == deployment.Annotations["deployment.kubernetes.io/revision"] {
		return api.DeploymentRollbackResult{}, fmt.Errorf("cannot roll back to current revision %q of ReplicaSet %q", revision, request.ReplicaSet)
	}
	deployment.Spec.Template = *replicaSet.Spec.Template.DeepCopy()
	delete(deployment.Spec.Template.Labels, appsv1.DefaultDeploymentUniqueLabelKey)
	if _, err := typed.AppsV1().Deployments(request.Namespace).Update(ctx, deployment, metav1.UpdateOptions{}); err != nil {
		return api.DeploymentRollbackResult{}, &api.ResourceActionError{
			Verb: "update", Group: "apps", Version: "v1", Resource: "deployments",
			Namespace: request.Namespace, Name: owner.Name, Err: err,
		}
	}
	return api.DeploymentRollbackResult{Namespace: request.Namespace, Deployment: owner.Name, ReplicaSet: replicaSet.Name}, nil
}

func deploymentOwner(replicaSet *appsv1.ReplicaSet) (metav1.OwnerReference, error) {
	for _, owner := range replicaSet.OwnerReferences {
		if owner.Controller != nil && *owner.Controller && owner.APIVersion == "apps/v1" && owner.Kind == "Deployment" && owner.Name != "" {
			return owner, nil
		}
	}
	return metav1.OwnerReference{}, fmt.Errorf("ReplicaSet %q is not controlled by a Deployment", replicaSet.Name)
}

func cloneStringMap(values map[string]string) map[string]string {
	if len(values) == 0 {
		return nil
	}
	clone := make(map[string]string, len(values))
	for key, value := range values {
		clone[key] = value
	}
	return clone
}

func isDaemonSetPod(pod *corev1.Pod) bool {
	for _, owner := range pod.OwnerReferences {
		if owner.Controller != nil && *owner.Controller && owner.Kind == "DaemonSet" {
			return true
		}
	}
	return false
}

func hasController(pod *corev1.Pod) bool {
	for _, owner := range pod.OwnerReferences {
		if owner.Controller != nil && *owner.Controller {
			return true
		}
	}
	return false
}

func podUsesEmptyDir(pod *corev1.Pod) bool {
	for _, volume := range pod.Spec.Volumes {
		if volume.EmptyDir != nil {
			return true
		}
	}
	return false
}
