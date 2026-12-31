package kube

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/k9k-app/k9k/backend/internal/api"
	appsv1 "k8s.io/api/apps/v1"
	authorizationv1 "k8s.io/api/authorization/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	"k8s.io/client-go/kubernetes/scheme"
	clientgotesting "k8s.io/client-go/testing"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
	metricsv1beta1 "k8s.io/metrics/pkg/apis/metrics/v1beta1"
	metricsfake "k8s.io/metrics/pkg/client/clientset/versioned/fake"
)

func TestCheckAccessCreatesSelfSubjectAccessReview(t *testing.T) {
	typed := fake.NewSimpleClientset()
	typed.PrependReactor("create", "selfsubjectaccessreviews", func(action clientgotesting.Action) (bool, runtime.Object, error) {
		created, ok := action.(clientgotesting.CreateAction)
		if !ok {
			t.Fatalf("action = %T, want CreateAction", action)
		}
		review, ok := created.GetObject().(*authorizationv1.SelfSubjectAccessReview)
		if !ok {
			t.Fatalf("object = %T, want SelfSubjectAccessReview", created.GetObject())
		}
		attributes := review.Spec.ResourceAttributes
		if attributes == nil {
			t.Fatal("missing resource attributes")
		}
		if got, want := *attributes, (authorizationv1.ResourceAttributes{Verb: "get", Group: "apps", Version: "v1", Resource: "deployments", Subresource: "scale", Namespace: "demo", Name: "api"}); got != want {
			t.Errorf("attributes = %#v, want %#v", got, want)
		}
		return true, &authorizationv1.SelfSubjectAccessReview{
			ObjectMeta: metav1.ObjectMeta{Name: "review"},
			Status: authorizationv1.SubjectAccessReviewStatus{
				Allowed:         false,
				Denied:          true,
				Reason:          "not permitted",
				EvaluationError: "authorizer warning",
			},
		}, nil
	})

	cluster := &Cluster{typed: typed}
	result, err := cluster.CheckAccess(context.Background(), api.AccessCheck{
		Verb: "get", Group: "apps", Version: "v1", Resource: "deployments", Subresource: "scale", Namespace: "demo", Name: "api",
	})
	if err != nil {
		t.Fatal(err)
	}
	if got, want := result, (api.AccessReview{Allowed: false, Denied: true, Reason: "not permitted", EvaluationError: "authorizer warning"}); got != want {
		t.Errorf("review = %#v, want %#v", got, want)
	}
}

func TestCheckAccessRequiresSelectedContext(t *testing.T) {
	_, err := (&Cluster{}).CheckAccess(context.Background(), api.AccessCheck{Verb: "get", Resource: "pods"})
	if err == nil || err.Error() != "no usable Kubernetes context is selected" {
		t.Errorf("error = %v", err)
	}
}

func TestEffectiveRBACResolvesOnlyDirectMatchingBindingsAndRules(t *testing.T) {
	objects := []runtime.Object{
		&rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Name: "pod-read", Namespace: "demo"}, Rules: []rbacv1.PolicyRule{{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"list", "get"}}}},
		&rbacv1.ClusterRole{ObjectMeta: metav1.ObjectMeta{Name: "events-read"}, Rules: []rbacv1.PolicyRule{{APIGroups: []string{""}, Resources: []string{"events"}, Verbs: []string{"watch"}}}},
		&rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Name: "api-reader", Namespace: "demo"}, RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: "pod-read"}, Subjects: []rbacv1.Subject{{Kind: "ServiceAccount", Name: "api"}}},
		&rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Name: "other-namespace", Namespace: "other"}, RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: "pod-read"}, Subjects: []rbacv1.Subject{{Kind: "ServiceAccount", Name: "api", Namespace: "other"}}},
		&rbacv1.ClusterRoleBinding{ObjectMeta: metav1.ObjectMeta{Name: "api-events"}, RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: "events-read"}, Subjects: []rbacv1.Subject{{Kind: "ServiceAccount", Name: "api", Namespace: "demo"}}},
		&rbacv1.ClusterRoleBinding{ObjectMeta: metav1.ObjectMeta{Name: "wrong-subject"}, RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: "events-read"}, Subjects: []rbacv1.Subject{{Kind: "User", Name: "api"}}},
	}
	cluster := &Cluster{typed: fake.NewSimpleClientset(objects...)}
	analysis, err := cluster.EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{SubjectKind: "ServiceAccount", SubjectName: "api", SubjectNamespace: "demo"})
	if err != nil {
		t.Fatal(err)
	}
	if analysis.Truncated || len(analysis.Bindings) != 2 {
		t.Fatalf("analysis = %#v", analysis)
	}
	if got, want := analysis.Bindings[0].Name, "api-events"; got != want {
		t.Errorf("first binding = %q, want %q", got, want)
	}
	if got, want := analysis.Bindings[1].Name, "api-reader"; got != want {
		t.Errorf("second binding = %q, want %q", got, want)
	}
	for _, binding := range analysis.Bindings {
		if !binding.RoleResolved || len(binding.Rules) != 1 {
			t.Errorf("binding = %#v", binding)
		}
	}
	if got := analysis.Bindings[1].Rules[0].Verbs; !reflect.DeepEqual(got, []string{"get", "list"}) {
		t.Errorf("sorted verbs = %#v", got)
	}
}

func TestEffectiveRBACKeepsPartialRoleReadFailuresVisible(t *testing.T) {
	typed := fake.NewSimpleClientset(&rbacv1.ClusterRoleBinding{
		ObjectMeta: metav1.ObjectMeta{Name: "broken"}, RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: "unreadable"}, Subjects: []rbacv1.Subject{{Kind: "User", Name: "alice"}},
	})
	typed.PrependReactor("get", "clusterroles", func(clientgotesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("forbidden")
	})
	analysis, err := (&Cluster{typed: typed}).EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{SubjectKind: "User", SubjectName: "alice"})
	if err != nil {
		t.Fatal(err)
	}
	if len(analysis.Bindings) != 1 || analysis.Bindings[0].RoleResolved || !strings.Contains(analysis.Bindings[0].Warning, "forbidden") {
		t.Errorf("partial analysis = %#v", analysis)
	}
}

func TestResolveNodeShellRequiresExactlyOneRunningOwnedDaemonSetPod(t *testing.T) {
	controller := true
	daemonSet := &appsv1.DaemonSet{
		ObjectMeta: metav1.ObjectMeta{Name: "trusted-shell", Namespace: "ops", UID: types.UID("daemonset-uid")},
		Spec:       appsv1.DaemonSetSpec{Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "trusted-shell"}}},
	}
	trustedPod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "trusted-shell-worker-a", Namespace: "ops", Labels: map[string]string{"app": "trusted-shell"}, OwnerReferences: []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "DaemonSet", Name: "trusted-shell", UID: daemonSet.UID, Controller: &controller}}},
		Spec:       corev1.PodSpec{NodeName: "worker-a", Containers: []corev1.Container{{Name: "shell", Image: "registry.example/trusted-shell@sha256:abc"}}},
		Status:     corev1.PodStatus{Phase: corev1.PodRunning},
	}
	unownedPod := trustedPod.DeepCopy()
	unownedPod.Name = "lookalike"
	unownedPod.OwnerReferences[0].UID = types.UID("other-daemonset")
	typed := fake.NewSimpleClientset(daemonSet, trustedPod, unownedPod)

	target, err := (&Cluster{typed: typed}).ResolveNodeShell(context.Background(), "worker-a", "ops", "trusted-shell", "shell")
	if err != nil {
		t.Fatal(err)
	}
	if got, want := target, (api.NodeShellTarget{Node: "worker-a", Namespace: "ops", DaemonSet: "trusted-shell", Pod: "trusted-shell-worker-a", Container: "shell"}); got != want {
		t.Errorf("target = %#v, want %#v", got, want)
	}

	if _, err := (&Cluster{typed: typed}).ResolveNodeShell(context.Background(), "worker-a", "ops", "trusted-shell", "missing"); err == nil {
		t.Fatal("missing container was accepted")
	}
	duplicate := trustedPod.DeepCopy()
	duplicate.Name = "trusted-shell-worker-a-replacement"
	if _, err := typed.CoreV1().Pods("ops").Create(context.Background(), duplicate, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := (&Cluster{typed: typed}).ResolveNodeShell(context.Background(), "worker-a", "ops", "trusted-shell", "shell"); err == nil {
		t.Fatal("ambiguous Pod target was accepted")
	}
}

func TestTriggerCronJobCreatesOwnedJobFromTemplate(t *testing.T) {
	cronJob := &batchv1.CronJob{
		ObjectMeta: metav1.ObjectMeta{Name: "nightly", Namespace: "demo", UID: types.UID("cronjob-uid")},
		Spec: batchv1.CronJobSpec{
			JobTemplate: batchv1.JobTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"workload": "nightly"}, Annotations: map[string]string{"team": "platform"}},
				Spec: batchv1.JobSpec{
					Template: corev1.PodTemplateSpec{
						Spec: corev1.PodSpec{
							RestartPolicy: corev1.RestartPolicyNever,
							Containers:    []corev1.Container{{Name: "job", Image: "busybox:1.36", Command: []string{"true"}}},
						},
					},
				},
			},
		},
	}
	typed := fake.NewSimpleClientset(cronJob)
	cluster := &Cluster{typed: typed}
	result, err := cluster.TriggerCronJob(context.Background(), api.CronJobTriggerRequest{Namespace: "demo", CronJob: "nightly"})
	if err != nil {
		t.Fatal(err)
	}
	if result.Namespace != "demo" || result.CronJob != "nightly" || result.Job == "" {
		t.Errorf("result = %#v", result)
	}
	job, err := typed.BatchV1().Jobs("demo").Get(context.Background(), result.Job, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if job.Labels["workload"] != "nightly" || job.Annotations["team"] != "platform" || len(job.OwnerReferences) != 1 {
		t.Fatalf("job metadata = %#v", job.ObjectMeta)
	}
	owner := job.OwnerReferences[0]
	if owner.APIVersion != "batch/v1" || owner.Kind != "CronJob" || owner.Name != "nightly" || owner.UID != "cronjob-uid" || owner.Controller == nil || !*owner.Controller {
		t.Errorf("owner = %#v", owner)
	}
	if len(job.Spec.Template.Spec.Containers) != 1 || job.Spec.Template.Spec.Containers[0].Image != "busybox:1.36" {
		t.Errorf("job template = %#v", job.Spec.Template.Spec)
	}
}

func TestRollbackDeploymentReplacesCompleteTemplateFromInactiveReplicaSet(t *testing.T) {
	controller := true
	replicaSet := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "web-old", Namespace: "demo", UID: types.UID("rs-uid"), OwnerReferences: []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "Deployment", Name: "web", Controller: &controller}}},
		Spec:       appsv1.ReplicaSetSpec{Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "web"}}, Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "web", Image: "nginx:1.27"}}}}},
		Status:     appsv1.ReplicaSetStatus{Replicas: 0},
	}
	deployment := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "web", Namespace: "demo"},
		Spec:       appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "web"}, Annotations: map[string]string{"new": "annotation"}}, Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "web", Image: "nginx:new"}}}}},
	}
	typed := fake.NewSimpleClientset(replicaSet, deployment)
	cluster := &Cluster{typed: typed}
	result, err := cluster.RollbackDeployment(context.Background(), api.DeploymentRollbackRequest{Namespace: "demo", ReplicaSet: "web-old", ExpectedRSUID: "rs-uid"})
	if err != nil {
		t.Fatal(err)
	}
	if got, want := result, (api.DeploymentRollbackResult{Namespace: "demo", Deployment: "web", ReplicaSet: "web-old"}); got != want {
		t.Errorf("result = %#v, want %#v", got, want)
	}
	updated, err := typed.AppsV1().Deployments("demo").Get(context.Background(), "web", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if got := updated.Spec.Template.Annotations; len(got) != 0 {
		t.Errorf("rollback retained newer template annotations: %#v", got)
	}
	if got := updated.Spec.Template.Spec.Containers[0].Image; got != "nginx:1.27" {
		t.Errorf("rollback image = %q", got)
	}
}

func TestRollbackDeploymentRejectsActiveOrStaleReplicaSet(t *testing.T) {
	controller := true
	replicaSet := &appsv1.ReplicaSet{ObjectMeta: metav1.ObjectMeta{Name: "web", Namespace: "demo", UID: types.UID("rs-uid"), OwnerReferences: []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "Deployment", Name: "web", Controller: &controller}}}, Status: appsv1.ReplicaSetStatus{Replicas: 1}}
	cluster := &Cluster{typed: fake.NewSimpleClientset(replicaSet)}
	if _, err := cluster.RollbackDeployment(context.Background(), api.DeploymentRollbackRequest{Namespace: "demo", ReplicaSet: "web", ExpectedRSUID: "wrong"}); err == nil {
		t.Fatal("stale ReplicaSet UID was accepted")
	}
	if _, err := cluster.RollbackDeployment(context.Background(), api.DeploymentRollbackRequest{Namespace: "demo", ReplicaSet: "web", ExpectedRSUID: "rs-uid"}); err == nil {
		t.Fatal("active ReplicaSet was accepted")
	}
}

func TestRollbackDeploymentRejectsCurrentRevisionAtZeroReplicas(t *testing.T) {
	controller := true
	const revisionKey = "deployment.kubernetes.io/revision"
	replicaSet := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "web-current", Namespace: "demo", UID: types.UID("rs-uid"), Annotations: map[string]string{revisionKey: "4"}, OwnerReferences: []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "Deployment", Name: "web", Controller: &controller}}},
		Spec:       appsv1.ReplicaSetSpec{Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "web", Image: "nginx:1.27"}}}}},
	}
	deployment := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "web", Namespace: "demo", Annotations: map[string]string{revisionKey: "4"}},
		Spec:       appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "web", Image: "nginx:new"}}}}},
	}
	typed := fake.NewSimpleClientset(replicaSet, deployment)
	cluster := &Cluster{typed: typed}
	if _, err := cluster.RollbackDeployment(context.Background(), api.DeploymentRollbackRequest{Namespace: "demo", ReplicaSet: "web-current", ExpectedRSUID: "rs-uid"}); err == nil {
		t.Fatal("current revision at zero replicas was accepted")
	} else if want := `cannot roll back to current revision "4" of ReplicaSet "web-current"`; err.Error() != want {
		t.Fatalf("RollbackDeployment error = %q, want %q", err.Error(), want)
	}
	got, err := typed.AppsV1().Deployments("demo").Get(context.Background(), "web", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if image := got.Spec.Template.Spec.Containers[0].Image; image != "nginx:new" {
		t.Errorf("deployment template was modified: image = %q", image)
	}
}

func TestRolloutHistoryReturnsOnlyBoundedDeploymentOwnedReplicaSets(t *testing.T) {
	controller := true
	deployment := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{
		Name: "web", Namespace: "demo", UID: types.UID("deployment-uid"), Annotations: map[string]string{"deployment.kubernetes.io/revision": "4"},
	}}
	owner := metav1.OwnerReference{APIVersion: "apps/v1", Kind: "Deployment", Name: "web", UID: deployment.UID, Controller: &controller}
	active := &appsv1.ReplicaSet{ObjectMeta: metav1.ObjectMeta{Name: "web-current", Namespace: "demo", UID: types.UID("rs-current"), Annotations: map[string]string{"deployment.kubernetes.io/revision": "4"}, OwnerReferences: []metav1.OwnerReference{owner}}, Status: appsv1.ReplicaSetStatus{Replicas: 1}}
	inactive := &appsv1.ReplicaSet{ObjectMeta: metav1.ObjectMeta{Name: "web-old", Namespace: "demo", UID: types.UID("rs-old"), Annotations: map[string]string{"deployment.kubernetes.io/revision": "3"}, OwnerReferences: []metav1.OwnerReference{owner}}, Spec: appsv1.ReplicaSetSpec{Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "web", Image: "nginx"}}}}}}
	unrelated := &appsv1.ReplicaSet{ObjectMeta: metav1.ObjectMeta{Name: "other", Namespace: "demo", UID: types.UID("other")}}
	cluster := &Cluster{typed: fake.NewSimpleClientset(deployment, active, inactive, unrelated)}
	history, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{Group: "apps", Version: "v1", Resource: "deployments", Namespace: "demo", Name: "web", ExpectedUID: "deployment-uid"})
	if err != nil {
		t.Fatal(err)
	}
	if history.WorkloadName != "web" || history.CurrentRevision != "4" || len(history.Revisions) != 2 {
		t.Fatalf("history = %#v", history)
	}
	if history.Revisions[0].Name != "web-current" || history.Revisions[0].RollbackEligible {
		t.Errorf("current revision = %#v", history.Revisions[0])
	}
	if history.Revisions[1].Name != "web-old" || !history.Revisions[1].RollbackEligible || history.Revisions[1].Active {
		t.Errorf("inactive revision = %#v", history.Revisions[1])
	}
	if _, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{Group: "apps", Version: "v1", Resource: "deployments", Namespace: "demo", Name: "web", ExpectedUID: "stale"}); err == nil {
		t.Fatal("stale workload UID was accepted")
	}
}

func TestRolloutHistoryExcludesCurrentRevisionAtZeroReplicas(t *testing.T) {
	controller := true
	deployment := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{
		Name: "web", Namespace: "demo", UID: types.UID("deployment-uid"), Annotations: map[string]string{"deployment.kubernetes.io/revision": "4"},
	}}
	owner := metav1.OwnerReference{APIVersion: "apps/v1", Kind: "Deployment", Name: "web", UID: deployment.UID, Controller: &controller}
	template := appsv1.ReplicaSetSpec{Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "web", Image: "nginx"}}}}}
	newRS := func(name, revision string) *appsv1.ReplicaSet {
		annotations := map[string]string{}
		if revision != "" {
			annotations["deployment.kubernetes.io/revision"] = revision
		}
		return &appsv1.ReplicaSet{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "demo", UID: types.UID(name), Annotations: annotations, OwnerReferences: []metav1.OwnerReference{owner}}, Spec: template}
	}
	cluster := &Cluster{typed: fake.NewSimpleClientset(deployment, newRS("web-current", "4"), newRS("web-old", "3"), newRS("web-unannotated", ""))}
	history, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{Group: "apps", Version: "v1", Resource: "deployments", Namespace: "demo", Name: "web", ExpectedUID: "deployment-uid"})
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]bool{}
	for _, revision := range history.Revisions {
		got[revision.Name] = revision.RollbackEligible
	}
	want := map[string]bool{"web-current": false, "web-old": true, "web-unannotated": true}
	if len(got) != len(want) {
		t.Fatalf("revisions = %#v", history.Revisions)
	}
	for name, eligible := range want {
		if got[name] != eligible {
			t.Errorf("%s RollbackEligible = %v, want %v", name, got[name], eligible)
		}
	}
}

func TestContextRenameAndDeleteModifyOnlyInactiveContextEntries(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config")
	raw := clientcmdapi.Config{
		CurrentContext: "active",
		Contexts: map[string]*clientcmdapi.Context{
			"active": {Cluster: "cluster-a", AuthInfo: "user-a", Namespace: "default"},
			"stage":  {Cluster: "cluster-b", AuthInfo: "user-b", Namespace: "platform"},
		},
	}
	if err := clientcmd.WriteToFile(raw, path); err != nil {
		t.Fatal(err)
	}
	rules := clientcmd.NewDefaultClientConfigLoadingRules()
	rules.ExplicitPath = path
	cluster := &Cluster{
		rules:   rules,
		config:  clientcmd.NewNonInteractiveDeferredLoadingClientConfig(rules, &clientcmd.ConfigOverrides{CurrentContext: "active"}),
		context: "active",
	}
	if err := cluster.RenameContext("stage", "production"); err != nil {
		t.Fatal(err)
	}
	updated, err := clientcmd.LoadFromFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, found := updated.Contexts["stage"]; found {
		t.Fatal("old context name remains in kubeconfig")
	}
	if got := updated.Contexts["production"]; got == nil || got.Cluster != "cluster-b" || got.AuthInfo != "user-b" || got.Namespace != "platform" {
		t.Errorf("renamed context = %#v", got)
	}
	if got := updated.Contexts["active"]; got == nil || got.Cluster != "cluster-a" || got.AuthInfo != "user-a" {
		t.Errorf("active context was unexpectedly changed = %#v", got)
	}
	if err := cluster.DeleteContext("production"); err != nil {
		t.Fatal(err)
	}
	updated, err = clientcmd.LoadFromFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, found := updated.Contexts["production"]; found {
		t.Fatal("deleted context remains in kubeconfig")
	}
	if err := cluster.DeleteContext("active"); err == nil {
		t.Fatal("deleting the active context unexpectedly succeeded")
	}
}

func TestSelectContextFailurePreservesLiveClientsAndActiveContext(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config")
	raw := clientcmdapi.Config{
		CurrentContext: "active",
		Contexts: map[string]*clientcmdapi.Context{
			"active": {Cluster: "working-cluster"},
			// The context itself is present, but its cluster reference cannot
			// produce a REST config. This is the failure mode that previously
			// changed c.context before retaining the old API clients.
			"broken": {Cluster: "missing-cluster"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"working-cluster": {Server: "https://kubernetes.example.test"},
		},
	}
	if err := clientcmd.WriteToFile(raw, path); err != nil {
		t.Fatal(err)
	}
	rules := clientcmd.NewDefaultClientConfigLoadingRules()
	rules.ExplicitPath = path
	cluster := &Cluster{rules: rules}
	if err := cluster.reload("active"); err != nil {
		t.Fatalf("initial reload = %v", err)
	}
	oldConfig, oldRest := cluster.config, cluster.rest
	oldDynamic, oldTyped := cluster.dynamic, cluster.typed
	oldDiscovery, oldMetrics := cluster.discovery, cluster.metrics

	if err := cluster.SelectContext("broken"); err == nil {
		t.Fatal("broken context selection unexpectedly succeeded")
	}
	if cluster.context != "active" || cluster.config != oldConfig || cluster.rest != oldRest ||
		cluster.dynamic != oldDynamic || cluster.typed != oldTyped || cluster.discovery != oldDiscovery || cluster.metrics != oldMetrics {
		t.Fatalf("failed selection replaced live state: context=%q configChanged=%t restChanged=%t dynamicChanged=%t typedChanged=%t discoveryChanged=%t metricsChanged=%t",
			cluster.context, cluster.config != oldConfig, cluster.rest != oldRest, cluster.dynamic != oldDynamic,
			cluster.typed != oldTyped, cluster.discovery != oldDiscovery, cluster.metrics != oldMetrics)
	}
	contexts, err := cluster.Contexts()
	if err != nil {
		t.Fatal(err)
	}
	if len(contexts) != 2 || !contexts[0].Active {
		t.Fatalf("contexts after failed selection = %#v, want active context preserved", contexts)
	}
}

func TestCopyContextPreservesReferencesAndChangesOnlyNamespace(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config")
	raw := clientcmdapi.Config{Contexts: map[string]*clientcmdapi.Context{
		"production": {Cluster: "cluster-prod", AuthInfo: "user-prod", Namespace: "production"},
	}}
	if err := clientcmd.WriteToFile(raw, path); err != nil {
		t.Fatal(err)
	}
	rules := clientcmd.NewDefaultClientConfigLoadingRules()
	rules.ExplicitPath = path
	cluster := &Cluster{rules: rules, config: clientcmd.NewNonInteractiveDeferredLoadingClientConfig(rules, &clientcmd.ConfigOverrides{})}
	if err := cluster.CopyContext("production", "staging", "stage"); err != nil {
		t.Fatal(err)
	}
	updated, err := clientcmd.LoadFromFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := updated.Contexts["staging"], (&clientcmdapi.Context{Cluster: "cluster-prod", AuthInfo: "user-prod", Namespace: "stage"}); got == nil || got.Cluster != want.Cluster || got.AuthInfo != want.AuthInfo || got.Namespace != want.Namespace {
		t.Errorf("copied context = %#v, want %#v", got, want)
	}
	if err := cluster.CopyContext("production", "staging", ""); err == nil {
		t.Fatal("duplicate context name was accepted")
	}
}

func TestInspectContextReportsOnlyReferenceNamesAndStructuralDiagnostics(t *testing.T) {
	raw := clientcmdapi.Config{
		CurrentContext: "production",
		Contexts: map[string]*clientcmdapi.Context{
			"production": {Cluster: "prod-cluster", AuthInfo: "deploy-user", Namespace: "production"},
			"staging":    {Cluster: "prod-cluster", AuthInfo: "deploy-user", Namespace: "stage"},
			"broken":     {Cluster: "missing-cluster", AuthInfo: "missing-user", Namespace: "INVALID_NAMESPACE"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"prod-cluster": {Server: "https://kubernetes.production.example", CertificateAuthorityData: []byte("private-ca")},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"deploy-user": {Token: "secret-token", ClientCertificateData: []byte("private-cert")},
		},
	}
	cluster := &Cluster{config: clientcmd.NewDefaultClientConfig(raw, &clientcmd.ConfigOverrides{})}

	inspection, err := cluster.InspectContext("production")
	if err != nil {
		t.Fatal(err)
	}
	if inspection.Context == nil || inspection.Context.Name != "production" || !inspection.Context.Active {
		t.Errorf("context = %#v", inspection.Context)
	}
	if got, want := inspection.Cluster, (api.KubeconfigReference{Name: "prod-cluster", Exists: true, UsedBy: []string{"production", "staging"}}); !reflect.DeepEqual(got, want) {
		t.Errorf("cluster reference = %#v, want %#v", got, want)
	}
	if got, want := inspection.AuthInfo, (api.KubeconfigReference{Name: "deploy-user", Exists: true, UsedBy: []string{"production", "staging"}}); !reflect.DeepEqual(got, want) {
		t.Errorf("auth reference = %#v, want %#v", got, want)
	}
	encoded, err := json.Marshal(inspection)
	if err != nil {
		t.Fatal(err)
	}
	for _, sensitive := range []string{"https://kubernetes.production.example", "private-ca", "secret-token", "private-cert"} {
		if strings.Contains(string(encoded), sensitive) {
			t.Errorf("inspection leaked sensitive kubeconfig value %q: %s", sensitive, encoded)
		}
	}

	broken, err := cluster.InspectContext("broken")
	if err != nil {
		t.Fatal(err)
	}
	if broken.Cluster.Exists || broken.AuthInfo.Exists || len(broken.Diagnostics) != 3 {
		t.Errorf("broken inspection = %#v", broken)
	}
}

func TestMetricsUsesMetricsAPIAndPreservesPodContainerUsage(t *testing.T) {
	timestamp := time.Date(2026, time.August, 6, 12, 0, 0, 0, time.UTC)
	podMetric := metricsv1beta1.PodMetrics{
		TypeMeta: metav1.TypeMeta{APIVersion: "metrics.k8s.io/v1beta1", Kind: "PodMetrics"}, ObjectMeta: metav1.ObjectMeta{Name: "api", Namespace: "demo"}, Timestamp: metav1.NewTime(timestamp), Window: metav1.Duration{Duration: 30 * time.Second},
		Containers: []metricsv1beta1.ContainerMetrics{
			{Name: "app", Usage: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("12m"), corev1.ResourceMemory: resource.MustParse("128Mi")}},
			{Name: "sidecar", Usage: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("3m"), corev1.ResourceMemory: resource.MustParse("64Mi")}},
		},
	}
	nodeMetric := metricsv1beta1.NodeMetrics{
		TypeMeta: metav1.TypeMeta{APIVersion: "metrics.k8s.io/v1beta1", Kind: "NodeMetrics"}, ObjectMeta: metav1.ObjectMeta{Name: "worker"}, Timestamp: metav1.NewTime(timestamp), Window: metav1.Duration{Duration: time.Minute},
		Usage: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("125m"), corev1.ResourceMemory: resource.MustParse("1Gi")},
	}
	metricClient := metricsfake.NewSimpleClientset()
	metricClient.PrependReactor("list", "pods", func(action clientgotesting.Action) (bool, runtime.Object, error) {
		return true, &metricsv1beta1.PodMetricsList{Items: []metricsv1beta1.PodMetrics{podMetric}}, nil
	})
	metricClient.PrependReactor("get", "nodes", func(action clientgotesting.Action) (bool, runtime.Object, error) {
		return true, &nodeMetric, nil
	})
	cluster := &Cluster{metrics: metricClient.MetricsV1beta1()}
	pods, err := cluster.Metrics(context.Background(), api.MetricsQuery{Version: "v1beta1", Resource: "pods", Namespace: "demo"})
	if err != nil {
		t.Fatal(err)
	}
	if len(pods) != 1 {
		t.Fatalf("pod metrics = %#v", pods)
	}
	pod := pods[0]
	if pod.APIVersion != "metrics.k8s.io/v1beta1" || pod.Name != "api" || pod.Namespace != "demo" || pod.Timestamp != timestamp || pod.Window != "30s" {
		t.Errorf("pod metadata = %#v", pod)
	}
	if got, want := pod.Usage, map[string]string{"cpu": "15m", "memory": "192Mi"}; !mapsEqual(got, want) {
		t.Errorf("aggregated usage = %#v, want %#v", got, want)
	}
	if len(pod.Containers) != 2 || pod.Containers[0].Usage["cpu"] != "12m" || pod.Containers[1].Usage["memory"] != "64Mi" {
		t.Errorf("container usage = %#v", pod.Containers)
	}

	nodes, err := cluster.Metrics(context.Background(), api.MetricsQuery{Version: "v1beta1", Resource: "nodes", Name: "worker"})
	if err != nil {
		t.Fatal(err)
	}
	if len(nodes) != 1 || nodes[0].Name != "worker" || nodes[0].Usage["cpu"] != "125m" || len(nodes[0].Containers) != 0 {
		t.Errorf("node metrics = %#v", nodes)
	}
}

func TestMetricsClassifiesAbsentAPIAndRequiresContext(t *testing.T) {
	if _, err := (&Cluster{}).Metrics(context.Background(), api.MetricsQuery{Resource: "pods"}); err == nil || err.Error() != "no usable Kubernetes context is selected" {
		t.Errorf("missing context error = %v", err)
	}
	err := normalizeMetricsError(apierrors.NewNotFound(schema.GroupResource{Group: "metrics.k8s.io", Resource: "pods"}, ""), "")
	var unavailable *api.MetricsUnavailableError
	if !errors.As(err, &unavailable) {
		t.Errorf("not found metrics API error must be unavailable, got %T: %v", err, err)
	}
	pod404 := normalizeMetricsError(apierrors.NewNotFound(schema.GroupResource{Group: "metrics.k8s.io", Resource: "pods"}, "new-pod"), "new-pod")
	if errors.As(pod404, &unavailable) {
		t.Errorf("object-level pod 404 must not be classified as MetricsUnavailableError, got %T: %v", pod404, pod404)
	}
}

func mapsEqual(left, right map[string]string) bool {
	if len(left) != len(right) {
		return false
	}
	for key, value := range left {
		if right[key] != value {
			return false
		}
	}
	return true
}

func TestDrainNodeBlocksUncontrolledPodsUnlessForced(t *testing.T) {
	controller := true
	pods := []runtime.Object{
		&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "worker"}, Spec: corev1.NodeSpec{Unschedulable: true}},
		&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "managed", Namespace: "demo", OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: "rs", Controller: &controller}}}, Spec: corev1.PodSpec{NodeName: "worker"}},
		&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "bare", Namespace: "demo"}, Spec: corev1.PodSpec{NodeName: "worker"}},
	}
	for _, force := range []bool{false, true} {
		cluster := &Cluster{typed: fake.NewSimpleClientset(pods...)}
		result, err := cluster.DrainNode(context.Background(), api.NodeDrainRequest{Node: "worker", Force: force})
		if err != nil {
			t.Fatal(err)
		}
		evicted := map[string]bool{}
		for _, pod := range result.Evicted {
			evicted[pod.Name] = true
		}
		if !evicted["managed"] {
			t.Errorf("force=%v: controller-owned Pod must be evicted: %#v", force, result)
		}
		if evicted["bare"] != force {
			t.Errorf("force=%v: bare Pod evicted=%v, blocked=%#v", force, evicted["bare"], result.Blocked)
		}
	}
}

func TestCheckAccessCoversAllowedDefaultDenyUnverifiedAndAPIError(t *testing.T) {
	t.Run("allowed trims input attributes", func(t *testing.T) {
		typed := fake.NewSimpleClientset()
		typed.PrependReactor("create", "selfsubjectaccessreviews", func(action clientgotesting.Action) (bool, runtime.Object, error) {
			review := action.(clientgotesting.CreateAction).GetObject().(*authorizationv1.SelfSubjectAccessReview)
			attrs := review.Spec.ResourceAttributes
			if attrs.Verb != "get" || attrs.Resource != "pods" || attrs.Subresource != "log" || attrs.Namespace != "team-a" {
				t.Errorf("unexpected attributes: %#v", attrs)
			}
			return true, &authorizationv1.SelfSubjectAccessReview{
				Status: authorizationv1.SubjectAccessReviewStatus{Allowed: true, Denied: false},
			}, nil
		})
		result, err := (&Cluster{typed: typed}).CheckAccess(context.Background(), api.AccessCheck{
			Verb: " get ", Version: " v1 ", Resource: " pods ", Subresource: " log ", Namespace: " team-a ",
		})
		if err != nil {
			t.Fatal(err)
		}
		if !result.Allowed || result.Denied || result.EvaluationError != "" {
			t.Fatalf("allowed review = %#v", result)
		}
	})

	t.Run("implicit RBAC default deny", func(t *testing.T) {
		typed := fake.NewSimpleClientset()
		typed.PrependReactor("create", "selfsubjectaccessreviews", func(clientgotesting.Action) (bool, runtime.Object, error) {
			return true, &authorizationv1.SelfSubjectAccessReview{
				Status: authorizationv1.SubjectAccessReviewStatus{Allowed: false, Denied: false},
			}, nil
		})
		result, err := (&Cluster{typed: typed}).CheckAccess(context.Background(), api.AccessCheck{Verb: "list", Resource: "pods"})
		if err != nil {
			t.Fatal(err)
		}
		if result.Allowed || result.Denied || result.EvaluationError != "" {
			t.Fatalf("implicit deny review = %#v", result)
		}
	})

	t.Run("unverified authorizer evaluation error", func(t *testing.T) {
		typed := fake.NewSimpleClientset()
		typed.PrependReactor("create", "selfsubjectaccessreviews", func(clientgotesting.Action) (bool, runtime.Object, error) {
			return true, &authorizationv1.SelfSubjectAccessReview{
				Status: authorizationv1.SubjectAccessReviewStatus{
					Allowed:         false,
					Denied:          false,
					EvaluationError: "webhook authorizer timed out",
				},
			}, nil
		})
		result, err := (&Cluster{typed: typed}).CheckAccess(context.Background(), api.AccessCheck{Verb: "update", Group: "apps", Version: "v1", Resource: "deployments", Namespace: "team-a"})
		if err != nil {
			t.Fatal(err)
		}
		if result.Allowed || result.EvaluationError != "webhook authorizer timed out" {
			t.Fatalf("unverified review = %#v", result)
		}
	})

	t.Run("selfsubjectaccessreview forbidden error", func(t *testing.T) {
		typed := fake.NewSimpleClientset()
		typed.PrependReactor("create", "selfsubjectaccessreviews", func(clientgotesting.Action) (bool, runtime.Object, error) {
			return true, nil, apierrors.NewForbidden(schema.GroupResource{Group: "authorization.k8s.io", Resource: "selfsubjectaccessreviews"}, "", errors.New("ssar forbidden"))
		})
		_, err := (&Cluster{typed: typed}).CheckAccess(context.Background(), api.AccessCheck{Verb: "get", Resource: "pods"})
		if !apierrors.IsForbidden(err) {
			t.Fatalf("err = %v, want Forbidden", err)
		}
	})
}

func TestEffectiveRBACPartialForbiddenDanglingAndClusterRoleDeduplication(t *testing.T) {
	objects := []runtime.Object{
		&rbacv1.ClusterRole{
			ObjectMeta: metav1.ObjectMeta{Name: "view"},
			Rules:      []rbacv1.PolicyRule{{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"get", "list"}}},
		},
		&rbacv1.RoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: "team-a-view", Namespace: "team-a"},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: "view"},
			Subjects:   []rbacv1.Subject{{Kind: "User", Name: "alice"}},
		},
		&rbacv1.RoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: "team-b-view", Namespace: "team-b"},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: "view"},
			Subjects:   []rbacv1.Subject{{Kind: "User", Name: "alice"}},
		},
		&rbacv1.RoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: "dangling-rb", Namespace: "team-a"},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: "deleted-role"},
			Subjects:   []rbacv1.Subject{{Kind: "User", Name: "alice"}},
		},
		&rbacv1.ClusterRoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: "forbidden-crb"},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "ClusterRole", Name: "secret-admin"},
			Subjects:   []rbacv1.Subject{{Kind: "User", Name: "alice"}},
		},
	}
	typed := fake.NewSimpleClientset(objects...)
	viewFetches := 0
	typed.PrependReactor("get", "clusterroles", func(action clientgotesting.Action) (bool, runtime.Object, error) {
		getAction := action.(clientgotesting.GetAction)
		switch getAction.GetName() {
		case "view":
			viewFetches++
			return false, nil, nil
		case "secret-admin":
			return true, nil, apierrors.NewForbidden(schema.GroupResource{Group: "rbac.authorization.k8s.io", Resource: "clusterroles"}, "secret-admin", errors.New("cannot get clusterrole"))
		default:
			return false, nil, nil
		}
	})

	analysis, err := (&Cluster{typed: typed}).EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{
		SubjectKind: "User", SubjectName: "alice",
	})
	if err != nil {
		t.Fatal(err)
	}
	if viewFetches != 1 {
		t.Errorf("ClusterRole view was fetched %d times across two namespaces, want 1 deduplicated fetch", viewFetches)
	}
	if len(analysis.Bindings) != 4 {
		t.Fatalf("bindings count = %d, want 4: %#v", len(analysis.Bindings), analysis.Bindings)
	}

	// Ensure unresolved bindings serialize rules as [] (never null, which breaks Swift decoding).
	encoded, err := json.Marshal(analysis)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(encoded), `"rules":null`) {
		t.Fatalf("EffectiveRBAC JSON serialized null rules slice: %s", encoded)
	}

	var sawDangling, sawForbidden bool
	for _, binding := range analysis.Bindings {
		switch binding.Name {
		case "dangling-rb":
			sawDangling = true
			if binding.RoleResolved || !strings.Contains(binding.Warning, "not found") || !strings.Contains(binding.Warning, "dangling") {
				t.Errorf("dangling-rb = %#v, want unresolved not-found/dangling warning", binding)
			}
		case "forbidden-crb":
			sawForbidden = true
			if binding.RoleResolved || !strings.Contains(binding.Warning, "Permission denied") || !strings.Contains(binding.Warning, "clusterroles") {
				t.Errorf("forbidden-crb = %#v, want unresolved forbidden clusterrole warning", binding)
			}
		}
	}
	if !sawDangling || !sawForbidden {
		t.Fatalf("missing expected unresolved bindings: dangling=%v forbidden=%v", sawDangling, sawForbidden)
	}
}

func TestEffectiveRBACLeastPrivilegeNamespaceRecoveryAndRedaction(t *testing.T) {
	objects := []runtime.Object{
		&rbacv1.Role{
			ObjectMeta: metav1.ObjectMeta{Name: "team-a-pods", Namespace: "team-a"},
			Rules:      []rbacv1.PolicyRule{{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"get", "list"}}},
		},
		&rbacv1.RoleBinding{
			ObjectMeta: metav1.ObjectMeta{Name: "alice-team-a", Namespace: "team-a"},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: "team-a-pods"},
			Subjects:   []rbacv1.Subject{{Kind: "User", Name: "alice"}},
		},
	}
	typed := fake.NewSimpleClientset(objects...)
	typed.PrependReactor("list", "rolebindings", func(action clientgotesting.Action) (bool, runtime.Object, error) {
		if action.GetNamespace() == "" {
			return true, nil, apierrors.NewForbidden(
				schema.GroupResource{Group: "rbac.authorization.k8s.io", Resource: "rolebindings"},
				"",
				errors.New("denied at https://secret-control-plane.example.test:6443 with Bearer super-secret-bearer-token"),
			)
		}
		return false, nil, nil
	})
	typed.PrependReactor("list", "clusterrolebindings", func(clientgotesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(
			schema.GroupResource{Group: "rbac.authorization.k8s.io", Resource: "clusterrolebindings"},
			"",
			errors.New("clusterrolebindings forbidden"),
		)
	})

	cluster := &Cluster{typed: typed}

	// 1. Cluster-wide inspection fails cleanly with actionable namespace-scoping guidance and zero secret leakage.
	clusterWide, err := cluster.EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{
		SubjectKind: "User", SubjectName: "alice",
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(clusterWide.Bindings) != 0 {
		t.Fatalf("expected 0 bindings when cluster-wide RBAC lists are forbidden, got %#v", clusterWide.Bindings)
	}
	joinedWarnings := strings.Join(clusterWide.Warnings, "\n")
	if !strings.Contains(joinedWarnings, "Limit RoleBindings to a specific namespace") {
		t.Errorf("expected namespace-scoping recovery guidance in warnings: %s", joinedWarnings)
	}
	if !strings.Contains(joinedWarnings, "ClusterRoleBindings") {
		t.Errorf("expected ClusterRoleBindings warning in: %s", joinedWarnings)
	}
	for _, canary := range []string{"secret-control-plane.example.test", "super-secret-bearer-token"} {
		if strings.Contains(joinedWarnings, canary) {
			t.Errorf("EffectiveRBAC warning leaked %q: %s", canary, joinedWarnings)
		}
	}

	// 2. Narrowing bindingNamespace to team-a recovers namespaced grants while retaining ClusterRoleBindings warning.
	scoped, err := cluster.EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{
		SubjectKind: "User", SubjectName: "alice", BindingNamespace: "team-a",
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(scoped.Bindings) != 1 || scoped.Bindings[0].Name != "alice-team-a" || !scoped.Bindings[0].RoleResolved {
		t.Fatalf("scoped recovery bindings = %#v, want resolved alice-team-a", scoped.Bindings)
	}
}

func TestLocalTLSFakeAPIServerCheckAccessAndEffectiveRBACRecovery(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get("Authorization")
		isRestricted := auth == "Bearer restricted-token"
		w.Header().Set("Content-Type", "application/json")

		switch r.URL.Path {
		case "/apis/authorization.k8s.io/v1/selfsubjectaccessreviews":
			body, err := io.ReadAll(r.Body)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			var review authorizationv1.SelfSubjectAccessReview
			if _, _, err := scheme.Codecs.UniversalDeserializer().Decode(body, nil, &review); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			attrs := review.Spec.ResourceAttributes
			allowed := true
			denied := false
			reason := ""
			if isRestricted && attrs != nil {
				if attrs.Resource == "pods" && attrs.Verb == "list" && attrs.Namespace == "" {
					allowed = false
				} else if attrs.Resource == "pods" && attrs.Subresource == "log" {
					allowed = false
					denied = true
					reason = "least-privilege role omits pods/log"
				}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "authorization.k8s.io/v1",
				"kind":       "SelfSubjectAccessReview",
				"status": map[string]any{
					"allowed": allowed,
					"denied":  denied,
					"reason":  reason,
				},
			})

		case "/apis/rbac.authorization.k8s.io/v1/rolebindings":
			if isRestricted {
				w.WriteHeader(http.StatusForbidden)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "Forbidden", "code": 403,
					"message": `rolebindings.rbac.authorization.k8s.io is forbidden at the cluster scope`,
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "rbac.authorization.k8s.io/v1",
				"kind":       "RoleBindingList",
				"items": []map[string]any{{
					"metadata": map[string]any{"name": "api-pod-reader", "namespace": "team-a"},
					"roleRef":  map[string]any{"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "pod-reader"},
					"subjects": []map[string]any{{"kind": "ServiceAccount", "name": "api", "namespace": "team-a"}},
				}},
			})

		case "/apis/rbac.authorization.k8s.io/v1/namespaces/team-a/rolebindings":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "rbac.authorization.k8s.io/v1",
				"kind":       "RoleBindingList",
				"items": []map[string]any{{
					"metadata": map[string]any{"name": "api-pod-reader", "namespace": "team-a"},
					"roleRef":  map[string]any{"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "pod-reader"},
					"subjects": []map[string]any{{"kind": "ServiceAccount", "name": "api", "namespace": "team-a"}},
				}},
			})

		case "/apis/rbac.authorization.k8s.io/v1/namespaces/team-a/roles/pod-reader":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "rbac.authorization.k8s.io/v1",
				"kind":       "Role",
				"metadata":   map[string]any{"name": "pod-reader", "namespace": "team-a"},
				"rules":      []map[string]any{{"apiGroups": []string{""}, "resources": []string{"pods"}, "verbs": []string{"get", "list"}}},
			})

		case "/apis/rbac.authorization.k8s.io/v1/clusterrolebindings":
			if isRestricted {
				w.WriteHeader(http.StatusForbidden)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "Forbidden", "code": 403,
					"message": `clusterrolebindings.rbac.authorization.k8s.io is forbidden`,
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "rbac.authorization.k8s.io/v1",
				"kind":       "ClusterRoleBindingList",
				"items": []map[string]any{{
					"metadata": map[string]any{"name": "api-events"},
					"roleRef":  map[string]any{"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "events-reader"},
					"subjects": []map[string]any{{"kind": "ServiceAccount", "name": "api", "namespace": "team-a"}},
				}},
			})

		case "/apis/rbac.authorization.k8s.io/v1/clusterroles/events-reader":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "rbac.authorization.k8s.io/v1",
				"kind":       "ClusterRole",
				"metadata":   map[string]any{"name": "events-reader"},
				"rules":      []map[string]any{{"apiGroups": []string{""}, "resources": []string{"events"}, "verbs": []string{"list"}}},
			})

		default:
			w.WriteHeader(http.StatusNotFound)
			_ = json.NewEncoder(w).Encode(map[string]any{"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "NotFound", "code": 404, "message": "not found"})
		}
	}))
	defer server.Close()

	kubeconfigPath := filepath.Join(t.TempDir(), "rbac-synthetic.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "restricted",
		Contexts: map[string]*clientcmdapi.Context{
			"restricted": {Cluster: "loopback", AuthInfo: "restricted", Namespace: "team-a"},
			"admin":      {Cluster: "loopback", AuthInfo: "admin", Namespace: "team-a"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"loopback": {Server: server.URL, InsecureSkipTLSVerify: true},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"restricted": {Token: "restricted-token"},
			"admin":      {Token: "admin-token"},
		},
	}, kubeconfigPath); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", t.TempDir())
	t.Setenv("KUBECONFIG", kubeconfigPath)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}

	// Restricted context: cluster-wide list denied, namespace-scoped list allowed, pods/log denied.
	clusterPods, err := cluster.CheckAccess(context.Background(), api.AccessCheck{Verb: "list", Version: "v1", Resource: "pods"})
	if err != nil || clusterPods.Allowed {
		t.Fatalf("restricted cluster pods CheckAccess = %#v err=%v, want allowed=false", clusterPods, err)
	}
	nsPods, err := cluster.CheckAccess(context.Background(), api.AccessCheck{Verb: "list", Version: "v1", Resource: "pods", Namespace: "team-a"})
	if err != nil || !nsPods.Allowed {
		t.Fatalf("restricted team-a pods CheckAccess = %#v err=%v, want allowed=true", nsPods, err)
	}
	logsCheck, err := cluster.CheckAccess(context.Background(), api.AccessCheck{Verb: "get", Version: "v1", Resource: "pods", Subresource: "log", Namespace: "team-a", Name: "web-0"})
	if err != nil || logsCheck.Allowed || !logsCheck.Denied {
		t.Fatalf("restricted pods/log CheckAccess = %#v err=%v, want allowed=false denied=true", logsCheck, err)
	}

	// Restricted EffectiveRBAC resolves team-a RoleBinding while reporting ClusterRoleBindings 403.
	partialRBAC, err := cluster.EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{
		SubjectKind: "ServiceAccount", SubjectName: "api", SubjectNamespace: "team-a",
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(partialRBAC.Bindings) != 1 || !partialRBAC.Bindings[0].RoleResolved {
		t.Fatalf("restricted EffectiveRBAC bindings = %#v, want 1 resolved RoleBinding", partialRBAC.Bindings)
	}
	if !strings.Contains(strings.Join(partialRBAC.Warnings, "\n"), "ClusterRoleBindings") {
		t.Errorf("restricted EffectiveRBAC missing ClusterRoleBindings warning: %#v", partialRBAC.Warnings)
	}

	// Switching to admin recovers both pods/log CheckAccess and ClusterRoleBindings inspection.
	if err := cluster.SelectContext("admin"); err != nil {
		t.Fatalf("SelectContext(admin) = %v", err)
	}
	adminLogs, err := cluster.CheckAccess(context.Background(), api.AccessCheck{Verb: "get", Version: "v1", Resource: "pods", Subresource: "log", Namespace: "team-a", Name: "web-0"})
	if err != nil || !adminLogs.Allowed {
		t.Fatalf("admin pods/log CheckAccess = %#v err=%v, want allowed=true", adminLogs, err)
	}
	fullRBAC, err := cluster.EffectiveRBAC(context.Background(), api.EffectiveRBACRequest{
		SubjectKind: "ServiceAccount", SubjectName: "api", SubjectNamespace: "team-a",
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(fullRBAC.Bindings) != 2 {
		t.Fatalf("admin EffectiveRBAC bindings = %#v, want 2 (ClusterRoleBinding + RoleBinding)", fullRBAC.Bindings)
	}
}

func TestRolloutHistoryReturnsBoundedStatefulSetControllerRevisions(t *testing.T) {
	controller := true
	sts := &appsv1.StatefulSet{
		ObjectMeta: metav1.ObjectMeta{Name: "db", Namespace: "demo", UID: types.UID("sts-uid")},
		Status: appsv1.StatefulSetStatus{
			CurrentRevision: "db-rev2",
			UpdateRevision:  "db-rev3",
		},
	}
	owner := metav1.OwnerReference{
		APIVersion: "apps/v1", Kind: "StatefulSet", Name: "db", UID: sts.UID, Controller: &controller,
	}
	rev1 := &appsv1.ControllerRevision{
		ObjectMeta: metav1.ObjectMeta{Name: "db-rev1", Namespace: "demo", UID: types.UID("cr-1"), OwnerReferences: []metav1.OwnerReference{owner}},
		Revision:   1,
	}
	rev2 := &appsv1.ControllerRevision{
		ObjectMeta: metav1.ObjectMeta{Name: "db-rev2", Namespace: "demo", UID: types.UID("cr-2"), OwnerReferences: []metav1.OwnerReference{owner}},
		Revision:   2,
	}
	rev3 := &appsv1.ControllerRevision{
		ObjectMeta: metav1.ObjectMeta{Name: "db-rev3", Namespace: "demo", UID: types.UID("cr-3"), OwnerReferences: []metav1.OwnerReference{owner}},
		Revision:   3,
	}
	unrelated := &appsv1.ControllerRevision{
		ObjectMeta: metav1.ObjectMeta{Name: "other-rev1", Namespace: "demo", UID: types.UID("cr-other")},
		Revision:   99,
	}

	cluster := &Cluster{typed: fake.NewSimpleClientset(sts, rev1, rev2, rev3, unrelated)}
	history, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{
		Group: "apps", Version: "v1", Resource: "statefulsets", Namespace: "demo", Name: "db", ExpectedUID: "sts-uid",
	})
	if err != nil {
		t.Fatal(err)
	}
	if history.WorkloadKind != "StatefulSet" || history.WorkloadName != "db" || history.CurrentRevision != "db-rev2" || history.UpdatedRevision != "db-rev3" {
		t.Fatalf("statefulset history header = %#v", history)
	}
	if len(history.Revisions) != 3 {
		t.Fatalf("expected 3 owned controller revisions, got %#v", history.Revisions)
	}
	if history.Revisions[0].Name != "db-rev3" || history.Revisions[0].Status != "Updating" || !history.Revisions[0].Active || history.Revisions[0].RollbackEligible {
		t.Errorf("rev3 = %#v, want Updating/Active/not-rollback-eligible", history.Revisions[0])
	}
	if history.Revisions[1].Name != "db-rev2" || history.Revisions[1].Status != "Current" || !history.Revisions[1].Active {
		t.Errorf("rev2 = %#v, want Current/Active", history.Revisions[1])
	}
	if history.Revisions[2].Name != "db-rev1" || history.Revisions[2].Status != "Historical" || history.Revisions[2].Active {
		t.Errorf("rev1 = %#v, want Historical/Inactive", history.Revisions[2])
	}

	if _, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{
		Group: "apps", Version: "v1", Resource: "statefulsets", Namespace: "demo", Name: "db", ExpectedUID: "stale-uid",
	}); !errors.Is(err, api.ErrManifestIdentityMismatch) {
		t.Fatalf("stale UID err = %v, want ErrManifestIdentityMismatch", err)
	}

	deniedTyped := fake.NewSimpleClientset(sts)
	deniedTyped.PrependReactor("list", "controllerrevisions", func(clientgotesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "controllerrevisions"}, "", errors.New("list cr denied"))
	})
	_, err = (&Cluster{typed: deniedTyped}).RolloutHistory(context.Background(), api.RolloutHistoryRequest{
		Group: "apps", Version: "v1", Resource: "statefulsets", Namespace: "demo", Name: "db", ExpectedUID: "sts-uid",
	})
	var actionErr *api.ResourceActionError
	if !errors.As(err, &actionErr) || actionErr.Verb != "list" || actionErr.Resource != "controllerrevisions" || !apierrors.IsForbidden(err) {
		t.Fatalf("forbidden controllerrevisions err = %T (%v), want *api.ResourceActionError(list/controllerrevisions)", err, err)
	}
}

func TestDrainNodeFailureReasonIsRedacted(t *testing.T) {
	controller := true
	typed := fake.NewSimpleClientset(
		&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "worker"}, Spec: corev1.NodeSpec{Unschedulable: true}},
		&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "managed", Namespace: "demo", OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: "rs", Controller: &controller}}}, Spec: corev1.PodSpec{NodeName: "worker"}},
	)
	typed.PrependReactor("create", "pods", func(clientgotesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("webhook denied: password=not-a-real-password")
	})
	result, err := (&Cluster{typed: typed}).DrainNode(context.Background(), api.NodeDrainRequest{Node: "worker"})
	if err != nil {
		t.Fatal(err)
	}
	if len(result.Failures) != 1 || !strings.Contains(result.Failures[0].Reason, "[REDACTED]") || strings.Contains(result.Failures[0].Reason, "not-a-real-password") {
		t.Errorf("failures = %#v", result.Failures)
	}
}
