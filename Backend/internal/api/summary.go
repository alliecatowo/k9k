package api

import (
	"fmt"
	"strings"
	"time"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// Summarize builds the canonical ResourceSummary shared by both the dynamic
// list/page path in internal/kube and the watch projection path in internal/api,
// guaranteeing consistent status and age formatting across snapshots and updates.
func Summarize(item *unstructured.Unstructured) ResourceSummary {
	status := SummaryStatus(item)
	created := item.GetCreationTimestamp().Time
	age := "—"
	if !created.IsZero() {
		age = HumanDuration(created)
	}
	return ResourceSummary{
		APIVersion:      item.GetAPIVersion(),
		Kind:            item.GetKind(),
		Namespace:       item.GetNamespace(),
		Name:            item.GetName(),
		UID:             string(item.GetUID()),
		ResourceVersion: item.GetResourceVersion(),
		CreatedAt:       created,
		Age:             age,
		Status:          status,
		Labels:          item.GetLabels(),
		Raw:             item.Object,
	}
}

func summarizeProjected(item *unstructured.Unstructured, paths []string) ResourceSummary {
	summary := Summarize(item)
	summary.Raw = nil
	if len(paths) == 0 {
		return summary
	}
	summary.Columns = make(map[string]string, len(paths))
	for _, path := range paths {
		if value := ProjectedValue(item.Object, path); value != "" {
			summary.Columns[path] = value
		}
	}
	return summary
}

// ProjectedValue resolves a simple dotted field path inside an unstructured
// Kubernetes object map and formats scalar values as strings.
func ProjectedValue(object map[string]any, path string) string {
	var current any = object
	for _, component := range strings.Split(path, ".") {
		values, ok := current.(map[string]any)
		if !ok {
			return ""
		}
		current = values[component]
	}
	switch value := current.(type) {
	case string:
		return value
	case bool:
		return fmt.Sprintf("%t", value)
	case int:
		return fmt.Sprintf("%d", value)
	case int32:
		return fmt.Sprintf("%d", value)
	case int64:
		return fmt.Sprintf("%d", value)
	case float64:
		return fmt.Sprintf("%v", value)
	default:
		return ""
	}
}

// SummaryStatus derives a concise display status for pods, built-in workload
// controllers, nodes, and schema-free CRDs.
func SummaryStatus(item *unstructured.Unstructured) string {
	if item == nil {
		return "Unknown"
	}
	if item.GetKind() == "Pod" && item.GetDeletionTimestamp() != nil && !item.GetDeletionTimestamp().IsZero() {
		return "Terminating"
	}
	if status, _, _ := unstructured.NestedString(item.Object, "status", "phase"); status != "" {
		return status
	}
	if status, _, _ := unstructured.NestedString(item.Object, "status", "state"); status != "" {
		return status
	}
	desired, found, _ := unstructured.NestedInt64(item.Object, "spec", "replicas")
	if !found {
		// In Kubernetes, omitted spec.replicas defaults to 1.
		desired = 1
	}
	ready, _, _ := unstructured.NestedInt64(item.Object, "status", "readyReplicas")
	switch item.GetKind() {
	case "Deployment", "StatefulSet", "ReplicaSet", "ReplicationController":
		if desired == 0 {
			return "Scaled to 0"
		}
		if ready >= desired {
			return "Ready"
		}
		return "Progressing"
	case "DaemonSet":
		desired, _, _ = unstructured.NestedInt64(item.Object, "status", "desiredNumberScheduled")
		available, _, _ := unstructured.NestedInt64(item.Object, "status", "numberAvailable")
		if desired == 0 {
			return "Idle"
		}
		if available >= desired {
			return "Ready"
		}
		return "Progressing"
	case "Job":
		if complete, _, _ := unstructured.NestedInt64(item.Object, "status", "succeeded"); complete > 0 {
			return "Succeeded"
		}
		if failed, _, _ := unstructured.NestedInt64(item.Object, "status", "failed"); failed > 0 {
			return "Failed"
		}
		return "Running"
	case "CronJob":
		if active, found, _ := unstructured.NestedSlice(item.Object, "status", "active"); found && len(active) > 0 {
			return "Active"
		}
		if lastSchedule, _, _ := unstructured.NestedString(item.Object, "status", "lastScheduleTime"); lastSchedule != "" {
			return "Scheduled"
		}
		return "Idle"
	case "Node":
		conditions, _, _ := unstructured.NestedSlice(item.Object, "status", "conditions")
		for _, condition := range conditions {
			if value, ok := condition.(map[string]any); ok && value["type"] == "Ready" {
				if value["status"] == "True" {
					return "Ready"
				}
				return "NotReady"
			}
		}
	}
	if status := schemaFreeConditionStatus(item); status != "" {
		return status
	}
	return "Unknown"
}

// schemaFreeConditionStatus uses Kubernetes' conventional Condition shape
// without assuming a CRD schema. It intentionally reads only scalar type and
// status fields, keeping a dynamic-resource browser useful even when the API
// server does not publish OpenAPI schemas for that resource.
func schemaFreeConditionStatus(item *unstructured.Unstructured) string {
	conditions, _, _ := unstructured.NestedSlice(item.Object, "status", "conditions")
	if len(conditions) == 0 {
		return ""
	}
	priority := []string{"Ready", "Healthy", "Available", "Established", "Succeeded"}
	for _, expected := range priority {
		for _, condition := range conditions {
			value, ok := condition.(map[string]any)
			if !ok || value["type"] != expected {
				continue
			}
			return conditionDisplayStatus(expected, fmt.Sprint(value["status"]))
		}
	}
	for _, condition := range conditions {
		value, ok := condition.(map[string]any)
		if !ok {
			continue
		}
		typeName, status := fmt.Sprint(value["type"]), fmt.Sprint(value["status"])
		if typeName != "" && status != "" && typeName != "<nil>" && status != "<nil>" {
			return typeName + " " + status
		}
	}
	return ""
}

func conditionDisplayStatus(conditionType, value string) string {
	switch conditionType {
	case "Ready":
		switch value {
		case "True":
			return "Ready"
		case "False":
			return "NotReady"
		default:
			return "Unknown"
		}
	case "Healthy":
		if value == "True" {
			return "Healthy"
		}
		if value == "False" {
			return "Unhealthy"
		}
	case "Available":
		if value == "True" {
			return "Available"
		}
		if value == "False" {
			return "Unavailable"
		}
	case "Established":
		if value == "True" {
			return "Established"
		}
		if value == "False" {
			return "NotEstablished"
		}
	case "Succeeded":
		if value == "True" {
			return "Succeeded"
		}
		if value == "False" {
			return "Failed"
		}
	}
	return "Unknown"
}

// HumanDuration formats elapsed time since created using consistent units
// across both snapshots and watch updates, clamping negative clock skew to 0s.
func HumanDuration(created time.Time) string {
	duration := time.Since(created)
	if duration < 0 {
		return "0s"
	}
	if duration < time.Minute {
		return fmt.Sprintf("%ds", int(duration.Seconds()))
	}
	if duration < time.Hour {
		return fmt.Sprintf("%dm", int(duration.Minutes()))
	}
	if duration < 24*time.Hour {
		return fmt.Sprintf("%dh", int(duration.Hours()))
	}
	if duration < 30*24*time.Hour {
		return fmt.Sprintf("%dd", int(duration.Hours()/24))
	}
	if duration < 365*24*time.Hour {
		return fmt.Sprintf("%dmo", int(duration.Hours()/(24*30)))
	}
	return fmt.Sprintf("%dy", int(duration.Hours()/(24*365)))
}
