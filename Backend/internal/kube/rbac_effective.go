package kube

import (
	"context"
	"fmt"
	"sort"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/api"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// These ceilings keep an explanatory RBAC read useful on clusters with broad
// group bindings without turning it into an unbounded cluster inventory. A
// ceiling is always represented in the response, never silently omitted.
const (
	effectiveRBACBindingLimit = 512
	effectiveRBACRoleLimit    = 128
)

// EffectiveRBAC resolves the RoleBinding/ClusterRoleBinding declarations that
// directly name the requested subject and copies the current rules from their
// Role or ClusterRole. It deliberately does not create a SubjectAccessReview:
// that would impersonate an arbitrary subject, and it cannot account for
// external authorizers or group membership anyway.
func (c *Cluster) EffectiveRBAC(ctx context.Context, request api.EffectiveRBACRequest) (api.EffectiveRBACAnalysis, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.EffectiveRBACAnalysis{}, api.ErrNoActiveContext
	}

	analysis := api.EffectiveRBACAnalysis{
		Subject:  api.EffectiveRBACSubject{Kind: request.SubjectKind, Name: request.SubjectName, Namespace: request.SubjectNamespace},
		Bindings: []api.EffectiveRBACBinding{},
		Warnings: []string{
			"Static RBAC explanation only: it is not an authorization decision. Use Check Access for the active kubeconfig identity.",
			"External authorizers, admission policy, and User/Group membership are not evaluated.",
		},
	}

	roleBindings, roleBindingTruncated, roleBindingWarning := listMatchingRoleBindings(ctx, typed, request)
	if roleBindingWarning != "" {
		analysis.Warnings = append(analysis.Warnings, roleBindingWarning)
	}
	clusterRoleBindings, clusterRoleBindingTruncated, clusterRoleBindingWarning := listMatchingClusterRoleBindings(ctx, typed, request)
	if clusterRoleBindingWarning != "" {
		analysis.Warnings = append(analysis.Warnings, clusterRoleBindingWarning)
	}
	analysis.Truncated = roleBindingTruncated || clusterRoleBindingTruncated
	if analysis.Truncated {
		analysis.Warnings = append(analysis.Warnings, fmt.Sprintf("Binding inspection reached the %d-object scan limit; matching grants beyond that boundary are not shown.", effectiveRBACBindingLimit))
	}

	bindings := make([]rbacBindingReference, 0, len(roleBindings)+len(clusterRoleBindings))
	for _, binding := range roleBindings {
		bindings = append(bindings, rbacBindingReference{kind: "RoleBinding", namespace: binding.Namespace, name: binding.Name, roleKind: binding.RoleRef.Kind, roleName: binding.RoleRef.Name, roleAPIGroup: binding.RoleRef.APIGroup})
	}
	for _, binding := range clusterRoleBindings {
		bindings = append(bindings, rbacBindingReference{kind: "ClusterRoleBinding", name: binding.Name, roleKind: binding.RoleRef.Kind, roleName: binding.RoleRef.Name, roleAPIGroup: binding.RoleRef.APIGroup})
	}
	sort.Slice(bindings, func(i, j int) bool {
		return strings.Join([]string{bindings[i].kind, bindings[i].namespace, bindings[i].name}, "\x00") < strings.Join([]string{bindings[j].kind, bindings[j].namespace, bindings[j].name}, "\x00")
	})

	roles := make(map[string]roleResolution)
	roleLimitHit := false
	for _, binding := range bindings {
		roleNamespace := binding.namespace
		if binding.roleKind == "ClusterRole" {
			roleNamespace = ""
		}
		key := strings.Join([]string{binding.roleKind, roleNamespace, binding.roleName}, "\x00")
		resolution, exists := roles[key]
		if !exists {
			if len(roles) >= effectiveRBACRoleLimit {
				resolution = roleResolution{warning: fmt.Sprintf("Role resolution reached the %d-role limit; rules for this binding are not shown.", effectiveRBACRoleLimit)}
				analysis.Truncated = true
				roleLimitHit = true
			} else {
				resolution = resolveRBACRole(ctx, typed, binding)
			}
			roles[key] = resolution
		}
		rules := resolution.rules
		if rules == nil {
			rules = []api.EffectiveRBACRule{}
		}
		analysis.Bindings = append(analysis.Bindings, api.EffectiveRBACBinding{
			Kind: binding.kind, Name: binding.name, Namespace: binding.namespace,
			RoleKind: binding.roleKind, RoleName: binding.roleName,
			Rules: rules, RoleResolved: resolution.warning == "", Warning: resolution.warning,
		})
	}
	if roleLimitHit {
		analysis.Warnings = append(analysis.Warnings, fmt.Sprintf("Role resolution is capped at %d distinct role references.", effectiveRBACRoleLimit))
	}
	return analysis, nil
}

type rbacBindingReference struct {
	kind, namespace, name, roleKind, roleName, roleAPIGroup string
}

type roleResolution struct {
	rules   []api.EffectiveRBACRule
	warning string
}

func listMatchingRoleBindings(ctx context.Context, typed kubernetes.Interface, request api.EffectiveRBACRequest) ([]rbacv1.RoleBinding, bool, string) {
	namespace := request.BindingNamespace
	items, truncated, err := listRoleBindingsBounded(ctx, typed, namespace)
	fallbackWarning := ""
	if err != nil && apierrors.IsForbidden(err) && namespace == "" && request.SubjectKind == "ServiceAccount" && request.SubjectNamespace != "" {
		// Least-privilege users may not list RoleBindings cluster-wide; fall
		// back cleanly to the ServiceAccount's own namespace with an explicit warning.
		fallbackWarning = fmt.Sprintf("Permission denied listing RoleBindings across namespaces; showing only RoleBindings in namespace %q (cross-namespace RoleBinding grants are not shown).", request.SubjectNamespace)
		namespace = request.SubjectNamespace
		items, truncated, err = listRoleBindingsBounded(ctx, typed, namespace)
	}
	if err != nil {
		detail := redactSensitiveDiagnosticText(err.Error())
		if apierrors.IsForbidden(err) {
			if namespace == "" {
				return nil, false, fmt.Sprintf("Permission denied listing RoleBindings across namespaces (missing list rbac.authorization.k8s.io/v1/rolebindings at cluster scope): %s. Limit RoleBindings to a specific namespace you can access, or switch context.", detail)
			}
			return nil, false, fmt.Sprintf("Permission denied listing RoleBindings in namespace %q (missing list rbac.authorization.k8s.io/v1/rolebindings in namespace %q): %s. Namespaced grants may be missing; try another namespace or switch context.", namespace, namespace, detail)
		}
		return nil, false, fmt.Sprintf("Could not list RoleBindings%s: %s. Namespaced grants may be missing.", displayRBACScope(namespace), detail)
	}
	result := make([]rbacv1.RoleBinding, 0, len(items))
	for _, item := range items {
		if bindingMentionsSubject(item.Subjects, request, item.Namespace) {
			result = append(result, item)
		}
	}
	return result, truncated, fallbackWarning
}

func listMatchingClusterRoleBindings(ctx context.Context, typed kubernetes.Interface, request api.EffectiveRBACRequest) ([]rbacv1.ClusterRoleBinding, bool, string) {
	items, truncated, err := listClusterRoleBindingsBounded(ctx, typed)
	if err != nil {
		detail := redactSensitiveDiagnosticText(err.Error())
		if apierrors.IsForbidden(err) {
			return nil, false, fmt.Sprintf("Permission denied listing ClusterRoleBindings (missing list rbac.authorization.k8s.io/v1/clusterrolebindings at cluster scope): %s. Cluster-wide grants may be missing; switch to a context with cluster RBAC read access to inspect ClusterRoleBindings.", detail)
		}
		return nil, false, fmt.Sprintf("Could not list ClusterRoleBindings: %s. Cluster-wide grants may be missing.", detail)
	}
	result := make([]rbacv1.ClusterRoleBinding, 0, len(items))
	for _, item := range items {
		if bindingMentionsSubject(item.Subjects, request, "") {
			result = append(result, item)
		}
	}
	return result, truncated, ""
}

func listRoleBindingsBounded(ctx context.Context, typed kubernetes.Interface, namespace string) ([]rbacv1.RoleBinding, bool, error) {
	result := make([]rbacv1.RoleBinding, 0)
	continueToken := ""
	for len(result) < effectiveRBACBindingLimit {
		remaining := int64(effectiveRBACBindingLimit - len(result))
		page, err := typed.RbacV1().RoleBindings(namespace).List(ctx, metav1.ListOptions{Limit: remaining, Continue: continueToken})
		if err != nil {
			return nil, false, err
		}
		if len(result)+len(page.Items) > effectiveRBACBindingLimit {
			take := effectiveRBACBindingLimit - len(result)
			result = append(result, page.Items[:take]...)
			return result, true, nil
		}
		result = append(result, page.Items...)
		if page.Continue == "" {
			return result, false, nil
		}
		continueToken = page.Continue
	}
	return result, true, nil
}

func listClusterRoleBindingsBounded(ctx context.Context, typed kubernetes.Interface) ([]rbacv1.ClusterRoleBinding, bool, error) {
	result := make([]rbacv1.ClusterRoleBinding, 0)
	continueToken := ""
	for len(result) < effectiveRBACBindingLimit {
		remaining := int64(effectiveRBACBindingLimit - len(result))
		page, err := typed.RbacV1().ClusterRoleBindings().List(ctx, metav1.ListOptions{Limit: remaining, Continue: continueToken})
		if err != nil {
			return nil, false, err
		}
		if len(result)+len(page.Items) > effectiveRBACBindingLimit {
			take := effectiveRBACBindingLimit - len(result)
			result = append(result, page.Items[:take]...)
			return result, true, nil
		}
		result = append(result, page.Items...)
		if page.Continue == "" {
			return result, false, nil
		}
		continueToken = page.Continue
	}
	return result, true, nil
}

func bindingMentionsSubject(subjects []rbacv1.Subject, request api.EffectiveRBACRequest, defaultNamespace string) bool {
	saUserName := ""
	if request.SubjectKind == "ServiceAccount" && request.SubjectNamespace != "" && request.SubjectName != "" {
		saUserName = "system:serviceaccount:" + request.SubjectNamespace + ":" + request.SubjectName
	}
	for _, subject := range subjects {
		// Kubernetes also matches ServiceAccounts bound via User: system:serviceaccount:<ns>:<name>.
		if saUserName != "" && subject.Kind == "User" && subject.Name == saUserName &&
			(subject.APIGroup == "" || subject.APIGroup == rbacv1.GroupName) {
			return true
		}
		if subject.Kind != request.SubjectKind || subject.Name != request.SubjectName {
			continue
		}
		if request.SubjectKind == "ServiceAccount" {
			if subject.APIGroup != "" {
				continue
			}
			namespace := subject.Namespace
			if namespace == "" {
				namespace = defaultNamespace
			}
			if namespace == request.SubjectNamespace {
				return true
			}
			continue
		}
		if subject.APIGroup == "" || subject.APIGroup == rbacv1.GroupName {
			return true
		}
	}
	return false
}

func resolveRBACRole(ctx context.Context, typed kubernetes.Interface, binding rbacBindingReference) roleResolution {
	if binding.roleAPIGroup != "" && binding.roleAPIGroup != rbacv1.GroupName {
		return roleResolution{warning: fmt.Sprintf("Unsupported roleRef apiGroup %q; expected %q.", binding.roleAPIGroup, rbacv1.GroupName)}
	}
	switch binding.roleKind {
	case "Role":
		if binding.namespace == "" {
			return roleResolution{warning: "RoleBinding references a namespaced Role without a namespace."}
		}
		role, err := typed.RbacV1().Roles(binding.namespace).Get(ctx, binding.roleName, metav1.GetOptions{})
		if err != nil {
			detail := redactSensitiveDiagnosticText(err.Error())
			if apierrors.IsForbidden(err) {
				return roleResolution{warning: fmt.Sprintf("Permission denied reading referenced Role %q in namespace %q (missing get rbac.authorization.k8s.io/v1/roles): %s", binding.roleName, binding.namespace, detail)}
			}
			if apierrors.IsNotFound(err) {
				return roleResolution{warning: fmt.Sprintf("Referenced Role %q was not found in namespace %q (dangling roleRef grants no permissions): %s", binding.roleName, binding.namespace, detail)}
			}
			return roleResolution{warning: fmt.Sprintf("Could not read referenced Role: %s", detail)}
		}
		return roleResolution{rules: effectiveRBACRules(role.Rules)}
	case "ClusterRole":
		role, err := typed.RbacV1().ClusterRoles().Get(ctx, binding.roleName, metav1.GetOptions{})
		if err != nil {
			detail := redactSensitiveDiagnosticText(err.Error())
			if apierrors.IsForbidden(err) {
				return roleResolution{warning: fmt.Sprintf("Permission denied reading referenced ClusterRole %q (missing get rbac.authorization.k8s.io/v1/clusterroles at cluster scope): %s", binding.roleName, detail)}
			}
			if apierrors.IsNotFound(err) {
				return roleResolution{warning: fmt.Sprintf("Referenced ClusterRole %q was not found (dangling roleRef grants no permissions): %s", binding.roleName, detail)}
			}
			return roleResolution{warning: fmt.Sprintf("Could not read referenced ClusterRole: %s", detail)}
		}
		return roleResolution{rules: effectiveRBACRules(role.Rules)}
	default:
		return roleResolution{warning: fmt.Sprintf("Unsupported roleRef kind %q; expected Role or ClusterRole.", binding.roleKind)}
	}
}

func effectiveRBACRules(rules []rbacv1.PolicyRule) []api.EffectiveRBACRule {
	result := make([]api.EffectiveRBACRule, 0, len(rules))
	for _, rule := range rules {
		result = append(result, api.EffectiveRBACRule{
			APIGroups: cloneSortedStrings(rule.APIGroups), Resources: cloneSortedStrings(rule.Resources), Verbs: cloneSortedStrings(rule.Verbs),
			ResourceNames: cloneSortedStrings(rule.ResourceNames), NonResourceURLs: cloneSortedStrings(rule.NonResourceURLs),
		})
	}
	sort.SliceStable(result, func(i, j int) bool {
		leftKey := strings.Join(result[i].Verbs, ",") + "\x00" + strings.Join(result[i].APIGroups, ",") + "\x00" + strings.Join(result[i].Resources, ",") + "\x00" + strings.Join(result[i].ResourceNames, ",") + "\x00" + strings.Join(result[i].NonResourceURLs, ",")
		rightKey := strings.Join(result[j].Verbs, ",") + "\x00" + strings.Join(result[j].APIGroups, ",") + "\x00" + strings.Join(result[j].Resources, ",") + "\x00" + strings.Join(result[j].ResourceNames, ",") + "\x00" + strings.Join(result[j].NonResourceURLs, ",")
		return leftKey < rightKey
	})
	return result
}

func cloneSortedStrings(values []string) []string {
	result := make([]string, len(values))
	copy(result, values)
	sort.Strings(result)
	return result
}

func displayRBACScope(namespace string) string {
	if namespace == "" {
		return " across namespaces"
	}
	return fmt.Sprintf(" in namespace %q", namespace)
}
