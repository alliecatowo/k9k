package kube

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	authorizationv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	eventsv1 "k8s.io/api/events/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/fields"
	"k8s.io/apimachinery/pkg/watch"
	metricsv1beta1 "k8s.io/metrics/pkg/apis/metrics/v1beta1"
)

const maxEventsListLimit int64 = 500

func (c *Cluster) Events(ctx context.Context, namespace, involvedUID string) ([]api.ClusterEvent, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return nil, api.ErrNoActiveContext
	}
	// Prefer events.k8s.io/v1 when served; fall back cleanly to core/v1.
	v1Opts := metav1.ListOptions{Limit: maxEventsListLimit}
	if involvedUID != "" {
		v1Opts.FieldSelector = fields.OneTermEqualSelector("regarding.uid", involvedUID).String()
	}
	if list, err := typed.EventsV1().Events(namespace).List(ctx, v1Opts); err == nil {
		items := make([]api.ClusterEvent, 0, len(list.Items))
		for i := range list.Items {
			items = append(items, clusterEventFromEventsV1(&list.Items[i]))
		}
		sort.Slice(items, func(i, j int) bool { return items[i].LastSeen.After(items[j].LastSeen) })
		return items, nil
	} else if !apierrors.IsNotFound(err) && !apierrors.IsMethodNotSupported(err) && !apierrors.IsForbidden(err) {
		return nil, err
	}

	options := metav1.ListOptions{Limit: maxEventsListLimit}
	if involvedUID != "" {
		options.FieldSelector = fields.OneTermEqualSelector("involvedObject.uid", involvedUID).String()
	}
	list, err := typed.CoreV1().Events(namespace).List(ctx, options)
	if err != nil {
		return nil, err
	}
	items := make([]api.ClusterEvent, 0, len(list.Items))
	for i := range list.Items {
		items = append(items, clusterEventFromCoreV1(&list.Items[i]))
	}
	sort.Slice(items, func(i, j int) bool { return items[i].LastSeen.After(items[j].LastSeen) })
	return items, nil
}

// WatchEvents streams live Kubernetes events, preferring events.k8s.io/v1 and
// falling back cleanly to core/v1 when unavailable or forbidden.
func (c *Cluster) WatchEvents(ctx context.Context, namespace, involvedUID, resourceVersion string) (watch.Interface, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return nil, api.ErrNoActiveContext
	}
	v1Opts := metav1.ListOptions{ResourceVersion: resourceVersion, AllowWatchBookmarks: true}
	if involvedUID != "" {
		v1Opts.FieldSelector = fields.OneTermEqualSelector("regarding.uid", involvedUID).String()
	}
	watcher, err := typed.EventsV1().Events(namespace).Watch(ctx, v1Opts)
	if err == nil {
		return watcher, nil
	}
	if !apierrors.IsNotFound(err) && !apierrors.IsMethodNotSupported(err) && !apierrors.IsForbidden(err) {
		return nil, err
	}
	coreOpts := metav1.ListOptions{ResourceVersion: resourceVersion, AllowWatchBookmarks: true}
	if involvedUID != "" {
		coreOpts.FieldSelector = fields.OneTermEqualSelector("involvedObject.uid", involvedUID).String()
	}
	return typed.CoreV1().Events(namespace).Watch(ctx, coreOpts)
}

func clusterEventFromEventsV1(event *eventsv1.Event) api.ClusterEvent {
	var last time.Time
	var count int32 = 1
	if event.Series != nil {
		if !event.Series.LastObservedTime.IsZero() {
			last = event.Series.LastObservedTime.Time
		}
		if event.Series.Count > 0 {
			count = event.Series.Count
		}
	} else if event.DeprecatedCount > 0 {
		count = event.DeprecatedCount
	}
	if last.IsZero() && !event.DeprecatedLastTimestamp.IsZero() {
		last = event.DeprecatedLastTimestamp.Time
	}
	if last.IsZero() && !event.EventTime.IsZero() {
		last = event.EventTime.Time
	}
	if last.IsZero() {
		last = event.CreationTimestamp.Time
	}
	first := event.DeprecatedFirstTimestamp.Time
	if first.IsZero() && !event.EventTime.IsZero() {
		first = event.EventTime.Time
	}
	source := event.ReportingController
	if source == "" {
		source = event.DeprecatedSource.Component
	}
	return api.ClusterEvent{
		Namespace: event.Namespace,
		Type:      event.Type,
		Reason:    event.Reason,
		Message:   event.Note,
		Count:     count,
		FirstSeen: first,
		LastSeen:  last,
		Source:    source,
	}
}

func clusterEventFromCoreV1(event *corev1.Event) api.ClusterEvent {
	last := event.LastTimestamp.Time
	if last.IsZero() {
		last = event.EventTime.Time
	}
	if last.IsZero() {
		last = event.CreationTimestamp.Time
	}
	return api.ClusterEvent{
		Namespace: event.Namespace,
		Type:      event.Type,
		Reason:    event.Reason,
		Message:   event.Message,
		Count:     event.Count,
		FirstSeen: event.FirstTimestamp.Time,
		LastSeen:  last,
		Source:    event.Source.Component,
	}
}

func (c *Cluster) Metrics(ctx context.Context, query api.MetricsQuery) ([]api.ResourceMetrics, error) {
	c.mu.RLock()
	client := c.metrics
	c.mu.RUnlock()
	if client == nil {
		return nil, api.ErrNoActiveContext
	}

	switch query.Resource {
	case "pods":
		if query.Name != "" {
			item, err := client.PodMetricses(query.Namespace).Get(ctx, query.Name, metav1.GetOptions{})
			if err != nil {
				return nil, normalizeMetricsError(err, query.Name)
			}
			return []api.ResourceMetrics{summarizePodMetrics(item)}, nil
		}
		list, err := client.PodMetricses(query.Namespace).List(ctx, metav1.ListOptions{})
		if err != nil {
			return nil, normalizeMetricsError(err, "")
		}
		result := make([]api.ResourceMetrics, 0, len(list.Items))
		for i := range list.Items {
			result = append(result, summarizePodMetrics(&list.Items[i]))
		}
		return result, nil
	case "nodes":
		if query.Name != "" {
			item, err := client.NodeMetricses().Get(ctx, query.Name, metav1.GetOptions{})
			if err != nil {
				return nil, normalizeMetricsError(err, query.Name)
			}
			return []api.ResourceMetrics{summarizeNodeMetrics(item)}, nil
		}
		list, err := client.NodeMetricses().List(ctx, metav1.ListOptions{})
		if err != nil {
			return nil, normalizeMetricsError(err, "")
		}
		result := make([]api.ResourceMetrics, 0, len(list.Items))
		for i := range list.Items {
			result = append(result, summarizeNodeMetrics(&list.Items[i]))
		}
		return result, nil
	default:
		return nil, fmt.Errorf("unsupported metrics resource %q", query.Resource)
	}
}

// normalizeMetricsError distinguishes an absent metrics.k8s.io API from a
// single-object 404 (for example a newly started Pod not yet scraped).
func normalizeMetricsError(err error, objectName string) error {
	if apierrors.IsServiceUnavailable(err) || apierrors.IsMethodNotSupported(err) {
		return &api.MetricsUnavailableError{Err: err}
	}
	if apierrors.IsNotFound(err) {
		if objectName != "" {
			var statusErr apierrors.APIStatus
			if errors.As(err, &statusErr) {
				status := statusErr.Status()
				if status.Details != nil && status.Details.Name != "" && !strings.Contains(strings.ToLower(status.Message), "could not find the requested resource") {
					return err
				}
			}
		}
		return &api.MetricsUnavailableError{Err: err}
	}
	return err
}

func summarizePodMetrics(item *metricsv1beta1.PodMetrics) api.ResourceMetrics {
	containers := make([]api.ContainerMetrics, 0, len(item.Containers))
	total := corev1.ResourceList{}
	for _, container := range item.Containers {
		containers = append(containers, api.ContainerMetrics{Name: container.Name, Usage: usageStrings(container.Usage)})
		for resource, quantity := range container.Usage {
			if prior, exists := total[resource]; exists {
				prior.Add(quantity)
				total[resource] = prior
			} else {
				total[resource] = quantity.DeepCopy()
			}
		}
	}
	return api.ResourceMetrics{
		APIVersion: "metrics.k8s.io/v1beta1", Resource: "pods", Namespace: item.Namespace, Name: item.Name,
		Timestamp: item.Timestamp.Time, Window: item.Window.Duration.String(), Usage: usageStrings(total), Containers: containers,
	}
}

func summarizeNodeMetrics(item *metricsv1beta1.NodeMetrics) api.ResourceMetrics {
	return api.ResourceMetrics{
		APIVersion: "metrics.k8s.io/v1beta1", Resource: "nodes", Name: item.Name,
		Timestamp: item.Timestamp.Time, Window: item.Window.Duration.String(), Usage: usageStrings(item.Usage), Containers: []api.ContainerMetrics{},
	}
}

func usageStrings(usage corev1.ResourceList) map[string]string {
	result := make(map[string]string, len(usage))
	for resource, quantity := range usage {
		result[string(resource)] = quantity.String()
	}
	return result
}

func (c *Cluster) CheckAccess(ctx context.Context, check api.AccessCheck) (api.AccessReview, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.AccessReview{}, api.ErrNoActiveContext
	}
	review, err := typed.AuthorizationV1().SelfSubjectAccessReviews().Create(ctx, &authorizationv1.SelfSubjectAccessReview{
		Spec: authorizationv1.SelfSubjectAccessReviewSpec{
			ResourceAttributes: &authorizationv1.ResourceAttributes{
				Verb:        strings.TrimSpace(check.Verb),
				Group:       strings.TrimSpace(check.Group),
				Version:     strings.TrimSpace(check.Version),
				Resource:    strings.TrimSpace(check.Resource),
				Subresource: strings.TrimSpace(check.Subresource),
				Namespace:   strings.TrimSpace(check.Namespace),
				Name:        strings.TrimSpace(check.Name),
			},
		},
	}, metav1.CreateOptions{})
	if err != nil {
		return api.AccessReview{}, err
	}
	return api.AccessReview{
		Allowed:         review.Status.Allowed,
		Denied:          review.Status.Denied,
		Reason:          protocol.SanitizeErrorMessage(review.Status.Reason),
		EvaluationError: protocol.SanitizeErrorMessage(review.Status.EvaluationError),
	}, nil
}
