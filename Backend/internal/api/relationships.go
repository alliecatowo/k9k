package api

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// XRay is intentionally finite. A relationship query is often run against a
// production namespace, so topology expansion must never turn a single click
// into an unbounded cluster crawl. The caps below bound both Kubernetes reads
// and the graph handed to Swift; truncation is reported on the graph rather
// than silently omitting objects.
const (
	maxRelationshipDepth          = 3
	maxRelationshipNodes          = 96
	maxRelationshipEdges          = 240
	maxRelationshipCandidateItems = 160
	maxRelationshipInventory      = 640
	maxRelationshipResolutions    = 48
	maxRelationshipObjectRefs     = 64
)

var errRelationshipResolutionLimit = errors.New("relationship resolution limit reached")

type relationshipObject struct {
	node   RelationshipNode
	object map[string]any
	labels map[string]string
	owners []ownerReference
	refs   []RelationshipNode
}

func newRelationshipObject(node RelationshipNode, object map[string]any) relationshipObject {
	var lbls map[string]string
	var owners []ownerReference
	var refs []RelationshipNode
	if len(object) > 0 {
		lbls, _, _ = unstructured.NestedStringMap(object, "metadata", "labels")
		owners = ownerReferences(object)
		refs = objectReferences(object, node.Namespace)
	}
	return relationshipObject{
		node:   node,
		object: object,
		labels: lbls,
		owners: owners,
		refs:   refs,
	}
}

type relationshipResolver struct {
	server      *Server
	types       map[string]relationshipType
	byReference map[string]relationshipObject
	resolved    int
}

// relationships builds a recursively resolved, namespace-bounded topology.
// It expands direct owners and declared references, then connects the known
// workload/service inventory to every resolved node through a breadth-first
// walk. This covers useful chains such as Deployment → ReplicaSet → Pod and
// Pod ← Service without ever probing arbitrary CRDs cluster-wide.
func (s *Server) relationships(ctx context.Context, params resourceParams) (RelationshipGraph, error) {
	root, err := s.cluster.Get(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
	if err != nil {
		return RelationshipGraph{}, err
	}
	graph := newRelationshipGraph(root)
	graph.MaxDepth = maxRelationshipDepth
	discovery, discoveryErr := s.cluster.Discovery(ctx)
	if discoveryErr != nil {
		graph.addWarning("Could not resolve referenced kinds: " + discoveryErr.Error())
	}
	byKind := relationshipTypes(discovery)
	inventory := s.relationshipInventory(ctx, byKind, root.GetNamespace(), &graph)
	rootRecord := newRelationshipObject(graph.Nodes[0], root.Object)
	byReference := map[string]relationshipObject{relationshipReferenceKey(rootRecord.node): rootRecord}
	for _, item := range inventory {
		if item.node.ID != graph.RootID {
			byReference[relationshipReferenceKey(item.node)] = item
		}
	}
	resolver := relationshipResolver{server: s, types: byKind, byReference: byReference}

	type pending struct {
		item  relationshipObject
		depth int
	}
	queue := []pending{{item: rootRecord, depth: 0}}
	visitedDepth := map[string]int{rootRecord.node.ID: 0}
	enqueue := func(item relationshipObject, depth int) {
		if item.node.ID == "" || len(item.object) == 0 || depth > maxRelationshipDepth {
			return
		}
		if previous, seen := visitedDepth[item.node.ID]; seen && previous <= depth {
			return
		}
		visitedDepth[item.node.ID] = depth
		queue = append(queue, pending{item: item, depth: depth})
	}

	resolveNode := func(node RelationshipNode) (RelationshipNode, relationshipObject, error) {
		return resolver.resolve(ctx, node)
	}

	for len(queue) > 0 {
		current := queue[0]
		queue = queue[1:]
		if current.depth >= maxRelationshipDepth {
			// Only report depth truncation if this leaf actually connects to
			// an unvisited neighbor that we declined to expand.
			if hasUnvisitedNeighbor(current.item, inventory, visitedDepth) {
				graph.markTruncated("Topology expansion reached the maximum depth of 3 hops.")
			}
			continue
		}

		for _, owner := range rootOwners(current.item.object) {
			ownerNamespace := current.item.node.Namespace
			group, version := groupVersion(owner.APIVersion)
			if typ, ok := byKind[group+"/"+version+"/"+owner.Kind]; ok && !typ.Namespaced {
				ownerNamespace = ""
			}
			node := RelationshipNode{
				ID:         relationshipID(owner.APIVersion, owner.Kind, ownerNamespace, owner.Name, string(owner.UID)),
				APIVersion: owner.APIVersion,
				Kind:       owner.Kind,
				Namespace:  ownerNamespace,
				Name:       owner.Name,
				UID:        string(owner.UID),
			}
			resolved, resolvedObject, resolveErr := resolveNode(node)
			if resolveErr != nil && !isMissingRelationshipKind(resolveErr) && !errors.Is(resolveErr, errRelationshipResolutionLimit) {
				graph.addWarning("Could not resolve owner " + owner.Kind + "/" + owner.Name + ": " + resolveErr.Error())
			}
			if errors.Is(resolveErr, errRelationshipResolutionLimit) {
				graph.markTruncated("Topology resolution was capped at 48 referenced objects.")
			}
			if graph.addBoundedNode(resolved) {
				graph.addBoundedEdge(resolved.ID, current.item.node.ID, "owner")
				enqueue(resolvedObject, current.depth+1)
			}
		}

		references, referencesTruncated := boundedObjectReferences(current.item.object, current.item.node.Namespace)
		if referencesTruncated {
			graph.markTruncated("A resource declared more than 64 direct references; XRay kept the first 64.")
		}
		for _, reference := range references {
			group, version := groupVersion(reference.APIVersion)
			if typ, ok := byKind[group+"/"+version+"/"+reference.Kind]; ok && !typ.Namespaced {
				reference.Namespace = ""
				reference.ID = relationshipID(reference.APIVersion, reference.Kind, "", reference.Name, reference.UID)
			}
			resolved, resolvedObject, resolveErr := resolveNode(reference)
			if resolveErr != nil && !isMissingRelationshipKind(resolveErr) && !errors.Is(resolveErr, errRelationshipResolutionLimit) {
				graph.addWarning("Could not resolve reference " + reference.Kind + "/" + reference.Name + ": " + resolveErr.Error())
			}
			if errors.Is(resolveErr, errRelationshipResolutionLimit) {
				graph.markTruncated("Topology resolution was capped at 48 referenced objects.")
			}
			if graph.addBoundedNode(resolved) {
				graph.addBoundedEdge(current.item.node.ID, resolved.ID, "uses")
				enqueue(resolvedObject, current.depth+1)
			}
		}

		for _, candidate := range inventory {
			for _, edge := range relationshipEdgesBetween(current.item, candidate) {
				// Every candidate edge is incident to current, so accepting the
				// far endpoint before the edge preserves graph bounds and avoids
				// dangling edge references.
				if graph.addBoundedNode(candidate.node) {
					graph.addBoundedEdge(edge.From, edge.To, edge.Relation)
					enqueue(candidate, current.depth+1)
				}
			}
		}
	}
	graph.sort()
	return graph, nil
}

func hasUnvisitedNeighbor(item relationshipObject, inventory []relationshipObject, visitedDepth map[string]int) bool {
	for _, owner := range rootOwners(item.object) {
		id := relationshipID(owner.APIVersion, owner.Kind, item.node.Namespace, owner.Name, string(owner.UID))
		if _, seen := visitedDepth[id]; !seen {
			return true
		}
	}
	for _, ref := range item.refs {
		if _, seen := visitedDepth[ref.ID]; !seen {
			return true
		}
	}
	for _, candidate := range inventory {
		if _, seen := visitedDepth[candidate.node.ID]; seen {
			continue
		}
		if len(relationshipEdgesBetween(item, candidate)) > 0 {
			return true
		}
	}
	return false
}

// relationshipInventory performs one bounded first page per common workload
// kind. It asks for raw objects only inside the Go helper, never on the
// browser's resource.listPage IPC route, because selectors and references
// cannot be reconstructed from summaries alone.
func (s *Server) relationshipInventory(ctx context.Context, types map[string]relationshipType, namespace string, graph *RelationshipGraph) []relationshipObject {
	result := make([]relationshipObject, 0)
	for _, candidate := range relationshipCandidates(types) {
		if len(result) >= maxRelationshipInventory {
			graph.markTruncated("Topology candidate inventory was capped at 640 objects.")
			break
		}
		candidateNamespace := ""
		if candidate.Namespaced {
			candidateNamespace = namespace
			if candidateNamespace == "" {
				continue
			}
		}
		page, listErr := s.cluster.ListPage(ctx, candidate.GVR, candidateNamespace, candidate.Namespaced, ResourceListQuery{Limit: maxRelationshipCandidateItems, IncludeRaw: true})
		if listErr != nil {
			graph.addWarning("Could not inspect " + candidate.Kind + ": " + listErr.Error())
			continue
		}
		if page.Continue != "" || page.RemainingItemCount != nil && *page.RemainingItemCount > 0 {
			graph.markTruncated("Topology candidate inventory for " + candidate.Kind + " was capped at 160 objects.")
		}
		for _, summary := range page.Items {
			if len(result) >= maxRelationshipInventory {
				graph.markTruncated("Topology candidate inventory was capped at 640 objects.")
				break
			}
			if summary.Kind == "" {
				summary.Kind = candidate.Kind
			}
			if summary.APIVersion == "" {
				summary.APIVersion = apiVersionForGVR(candidate.GVR)
			}
			result = append(result, newRelationshipObject(relationshipNodeFromSummary(summary), summary.Raw))
		}
	}
	sort.Slice(result, func(i, j int) bool { return result[i].node.ID < result[j].node.ID })
	return result
}

func (r *relationshipResolver) resolve(ctx context.Context, node RelationshipNode) (RelationshipNode, relationshipObject, error) {
	if item, ok := r.byReference[relationshipReferenceKey(node)]; ok {
		return item.node, item, nil
	}
	if r.resolved >= maxRelationshipResolutions {
		return node, newRelationshipObject(node, nil), errRelationshipResolutionLimit
	}
	group, version := groupVersion(node.APIVersion)
	typ, ok := r.types[group+"/"+version+"/"+node.Kind]
	if !ok {
		return node, newRelationshipObject(node, nil), fmt.Errorf("kind is not discoverable")
	}
	if !typ.Namespaced {
		node.Namespace = ""
		node.ID = relationshipID(node.APIVersion, node.Kind, "", node.Name, node.UID)
	}
	r.resolved++
	object, err := r.server.cluster.Get(ctx, typ.GVR, node.Namespace, node.Name, typ.Namespaced)
	if err != nil {
		return node, newRelationshipObject(node, nil), err
	}
	resolved := relationshipNodeFromObject(object)
	item := newRelationshipObject(resolved, object.Object)
	r.byReference[relationshipReferenceKey(resolved)] = item
	return resolved, item, nil
}

func relationshipReferenceKey(node RelationshipNode) string {
	return node.APIVersion + ":" + node.Kind + ":" + node.Namespace + ":" + node.Name
}

func apiVersionForGVR(gvr schema.GroupVersionResource) string {
	if gvr.Group == "" {
		return gvr.Version
	}
	return gvr.Group + "/" + gvr.Version
}

func rootOwners(object map[string]any) []metav1.OwnerReference {
	resource := unstructured.Unstructured{Object: object}
	return resource.GetOwnerReferences()
}

func relationshipEdgesBetween(focal, candidate relationshipObject) []RelationshipEdge {
	if focal.node.ID == "" || candidate.node.ID == "" || focal.node.ID == candidate.node.ID || len(candidate.object) == 0 {
		return nil
	}
	edges := make([]RelationshipEdge, 0, 2)
	for _, owner := range candidate.owners {
		if focal.node.UID != "" && owner.UID == focal.node.UID {
			edges = append(edges, RelationshipEdge{From: focal.node.ID, To: candidate.node.ID, Relation: "owns"})
			break
		}
	}
	if focal.node.Kind == "Pod" && candidate.node.Kind == "Service" && selectorsMatch(candidate.object, focal.labels) {
		edges = append(edges, RelationshipEdge{From: candidate.node.ID, To: focal.node.ID, Relation: "routes"})
	}
	if candidate.node.Kind == "Pod" && focal.node.Kind != "Service" && focal.node.Kind != "PersistentVolumeClaim" && selectorsMatch(focal.object, candidate.labels) {
		edges = append(edges, RelationshipEdge{From: focal.node.ID, To: candidate.node.ID, Relation: "selects"})
	}
	if candidateReferencesNode(candidate.refs, focal.node) {
		edges = append(edges, RelationshipEdge{From: candidate.node.ID, To: focal.node.ID, Relation: "uses"})
	}
	return edges
}

func candidateReferencesNode(refs []RelationshipNode, target RelationshipNode) bool {
	for _, reference := range refs {
		if reference.Kind == target.Kind && reference.Name == target.Name && (reference.Namespace == "" || reference.Namespace == target.Namespace) {
			return true
		}
	}
	return false
}

type relationshipType struct {
	GVR        schema.GroupVersionResource
	Kind       string
	Namespaced bool
}

func relationshipTypes(types []ResourceType) map[string]relationshipType {
	result := make(map[string]relationshipType, len(types))
	for _, typ := range types {
		key := typ.Group + "/" + typ.Version + "/" + typ.Kind
		result[key] = relationshipType{GVR: schema.GroupVersionResource{Group: typ.Group, Version: typ.Version, Resource: typ.Resource}, Kind: typ.Kind, Namespaced: typ.Namespaced}
	}
	return result
}

func relationshipCandidates(types map[string]relationshipType) []relationshipType {
	wanted := map[string]string{
		"Pod":         "",
		"Service":     "",
		"Deployment":  "apps",
		"StatefulSet": "apps",
		"DaemonSet":   "apps",
		"ReplicaSet":  "apps",
		"Job":         "batch",
		"CronJob":     "batch",
	}
	result := make([]relationshipType, 0, len(wanted))
	for _, typ := range types {
		expectedGroup, ok := wanted[typ.Kind]
		if ok && typ.GVR.Group == expectedGroup {
			result = append(result, typ)
		}
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Kind < result[j].Kind })
	return result
}

func isMissingRelationshipKind(err error) bool {
	return strings.Contains(err.Error(), "not discoverable")
}

func groupVersion(apiVersion string) (string, string) {
	parts := strings.Split(strings.TrimSpace(apiVersion), "/")
	if len(parts) == 1 {
		return "", parts[0]
	}
	return strings.Join(parts[:len(parts)-1], "/"), parts[len(parts)-1]
}

func newRelationshipGraph(root *unstructured.Unstructured) RelationshipGraph {
	node := relationshipNodeFromObject(root)
	return RelationshipGraph{RootID: node.ID, Nodes: []RelationshipNode{node}, Edges: []RelationshipEdge{}, Warnings: []string{}}
}

func relationshipNodeFromObject(object *unstructured.Unstructured) RelationshipNode {
	if object == nil {
		return RelationshipNode{}
	}
	return RelationshipNode{
		ID:         relationshipID(object.GetAPIVersion(), object.GetKind(), object.GetNamespace(), object.GetName(), string(object.GetUID())),
		APIVersion: object.GetAPIVersion(),
		Kind:       object.GetKind(),
		Namespace:  object.GetNamespace(),
		Name:       object.GetName(),
		UID:        string(object.GetUID()),
		Status:     SummaryStatus(object),
		Resolved:   true,
	}
}

func relationshipNodeFromSummary(item ResourceSummary) RelationshipNode {
	return RelationshipNode{ID: relationshipID(item.APIVersion, item.Kind, item.Namespace, item.Name, item.UID), APIVersion: item.APIVersion, Kind: item.Kind, Namespace: item.Namespace, Name: item.Name, UID: item.UID, Status: item.Status, Resolved: true}
}

func relationshipID(apiVersion, kind, namespace, name, uid string) string {
	if uid != "" {
		return "uid:" + uid
	}
	return "ref:" + apiVersion + ":" + kind + ":" + namespace + ":" + name
}

// addBoundedNode keeps topology output finite while preserving any earlier
// resolved identity for an existing node and reconciling ref:/uid: duplicates
// that refer to the same Kubernetes object. Returning false means callers must
// not add an edge that would point at an omitted node.
func (g *RelationshipGraph) addBoundedNode(node RelationshipNode) bool {
	if node.ID == "" {
		return false
	}
	refID := relationshipID(node.APIVersion, node.Kind, node.Namespace, node.Name, "")
	for index := range g.Nodes {
		existing := g.Nodes[index]
		if existing.ID == node.ID {
			if node.Resolved {
				g.Nodes[index] = node
			}
			return true
		}
		// Reconcile an unresolved ref: placeholder with its newly resolved uid: node.
		existingRefID := relationshipID(existing.APIVersion, existing.Kind, existing.Namespace, existing.Name, "")
		if existing.ID == refID && strings.HasPrefix(existing.ID, "ref:") && strings.HasPrefix(node.ID, "uid:") {
			oldID := existing.ID
			g.Nodes[index] = node
			g.rewriteEdgeID(oldID, node.ID)
			return true
		}
		if node.ID == refID && existingRefID == refID && strings.HasPrefix(node.ID, "ref:") && strings.HasPrefix(existing.ID, "uid:") {
			return true
		}
	}
	if len(g.Nodes) >= maxRelationshipNodes {
		g.markTruncated("Topology was capped at 96 nodes.")
		return false
	}
	g.Nodes = append(g.Nodes, node)
	return true
}

func (g *RelationshipGraph) rewriteEdgeID(oldID, newID string) {
	for i := range g.Edges {
		if g.Edges[i].From == oldID {
			g.Edges[i].From = newID
		}
		if g.Edges[i].To == oldID {
			g.Edges[i].To = newID
		}
	}
}

func (g *RelationshipGraph) addBoundedEdge(from, to, relation string) {
	if from == "" || to == "" || from == to {
		return
	}
	for _, edge := range g.Edges {
		if edge.From == from && edge.To == to && edge.Relation == relation {
			return
		}
		// The BFS can discover a parent/child pair both through the child's
		// ownerReference and through the parent's reverse inventory scan. Keep
		// the first, focal-friendly spelling (owner or owns) rather than draw
		// the same line twice with contradictory labels.
		if edge.From == from && edge.To == to && ((edge.Relation == "owner" && relation == "owns") || (edge.Relation == "owns" && relation == "owner")) {
			return
		}
	}
	if len(g.Edges) >= maxRelationshipEdges {
		g.markTruncated("Topology was capped at 240 edges.")
		return
	}
	g.Edges = append(g.Edges, RelationshipEdge{From: from, To: to, Relation: relation})
}

func (g *RelationshipGraph) addWarning(warning string) {
	// Warnings travel inside a successful result, so the protocol's error
	// redaction never sees them; client-go error text is sanitized here.
	warning = strings.TrimSpace(protocol.SanitizeErrorMessage(warning))
	if warning == "" {
		return
	}
	for _, existing := range g.Warnings {
		if existing == warning {
			return
		}
	}
	g.Warnings = append(g.Warnings, warning)
}

func (g *RelationshipGraph) markTruncated(warning string) {
	g.Truncated = true
	g.addWarning(warning)
}

func (g *RelationshipGraph) sort() {
	sort.Slice(g.Nodes, func(i, j int) bool { return g.Nodes[i].ID < g.Nodes[j].ID })
	sort.Slice(g.Edges, func(i, j int) bool {
		if g.Edges[i].Relation == g.Edges[j].Relation {
			if g.Edges[i].From == g.Edges[j].From {
				return g.Edges[i].To < g.Edges[j].To
			}
			return g.Edges[i].From < g.Edges[j].From
		}
		return g.Edges[i].Relation < g.Edges[j].Relation
	})
	sort.Strings(g.Warnings)
}

type ownerReference struct{ UID string }

func ownerReferences(object map[string]any) []ownerReference {
	items, _, _ := unstructured.NestedSlice(object, "metadata", "ownerReferences")
	result := make([]ownerReference, 0, len(items))
	for _, item := range items {
		if value, ok := item.(map[string]any); ok {
			if uid, ok := value["uid"].(string); ok && uid != "" {
				result = append(result, ownerReference{UID: uid})
			}
		}
	}
	return result
}

func selectorsMatch(object map[string]any, objectLabels map[string]string) bool {
	if len(objectLabels) == 0 {
		return false
	}
	rawSelector, found, _ := unstructured.NestedMap(object, "spec", "selector")
	if !found || len(rawSelector) == 0 {
		return false
	}
	// Structured workload selector (matchLabels / matchExpressions).
	_, hasMatchLabels := rawSelector["matchLabels"]
	_, hasMatchExprs := rawSelector["matchExpressions"]
	if hasMatchLabels || hasMatchExprs {
		var labelSelector metav1.LabelSelector
		if err := runtime.DefaultUnstructuredConverter.FromUnstructured(rawSelector, &labelSelector); err != nil {
			return false
		}
		if len(labelSelector.MatchLabels) == 0 && len(labelSelector.MatchExpressions) == 0 {
			return false
		}
		selector, err := metav1.LabelSelectorAsSelector(&labelSelector)
		if err != nil {
			return false
		}
		return selector.Matches(labels.Set(objectLabels))
	}
	// Flat map selector (e.g. Service.spec.selector).
	flat := make(map[string]string, len(rawSelector))
	for key, val := range rawSelector {
		strVal, ok := val.(string)
		if !ok {
			return false
		}
		flat[key] = strVal
	}
	if len(flat) == 0 {
		return false
	}
	return labels.SelectorFromSet(flat).Matches(labels.Set(objectLabels))
}

func objectReferences(object map[string]any, namespace string) []RelationshipNode {
	references, _ := boundedObjectReferences(object, namespace)
	return references
}

func boundedObjectReferences(object map[string]any, namespace string) ([]RelationshipNode, bool) {
	result := []RelationshipNode{}
	seen := map[string]bool{}
	const clusterScopedReference = "\x00"
	truncated := false
	add := func(apiVersion, kind, referenceNamespace, name string) {
		apiVersion = strings.TrimSpace(apiVersion)
		kind = strings.TrimSpace(kind)
		name = strings.TrimSpace(name)
		if apiVersion == "" {
			apiVersion = "v1"
		}
		if referenceNamespace == clusterScopedReference {
			referenceNamespace = ""
		} else if referenceNamespace == "" {
			referenceNamespace = namespace
		}
		if kind == "" || name == "" {
			return
		}
		node := RelationshipNode{ID: relationshipID(apiVersion, kind, referenceNamespace, name, ""), APIVersion: apiVersion, Kind: kind, Namespace: referenceNamespace, Name: name}
		if !seen[node.ID] {
			if len(result) >= maxRelationshipObjectRefs {
				truncated = true
				return
			}
			seen[node.ID] = true
			result = append(result, node)
		}
	}
	apiVersionForReference := func(item map[string]any) string {
		if apiVersion, ok := item["apiVersion"].(string); ok && apiVersion != "" {
			return apiVersion
		}
		if group, ok := item["apiGroup"].(string); ok && group != "" {
			return group + "/v1"
		}
		return "v1"
	}
	var visit func(any, string, string)
	visit = func(value any, key, parentKey string) {
		switch item := value.(type) {
		case map[string]any:
			name, hasName := item["name"].(string)
			referenceNamespace, _ := item["namespace"].(string)
			kind := ""
			apiVersion := "v1"
			switch key {
			case "configMapKeyRef", "configMapRef", "configMap":
				kind = "ConfigMap"
			case "secretKeyRef", "secretRef", "imagePullSecrets", "secret":
				kind = "Secret"
			case "persistentVolumeClaim":
				kind = "PersistentVolumeClaim"
			case "service":
				// networking.k8s.io/v1 Ingress backends and Gateway-style
				// backends commonly declare {service: {name: …}}.
				kind = "Service"
			case "roleRef":
				// RoleBinding/ClusterRoleBinding point at the policy object
				// through apiGroup rather than apiVersion.
				apiVersion = apiVersionForReference(item)
				if roleKind, ok := item["kind"].(string); ok && (roleKind == "Role" || roleKind == "ClusterRole") {
					kind = roleKind
					if roleKind == "ClusterRole" {
						referenceNamespace = clusterScopedReference
					}
				}
			case "targetRef", "scaleTargetRef", "objectReference":
				// These Kubernetes ObjectReference-shaped fields are explicit
				// declarations, unlike arbitrary {kind,name} user data in CRDs.
				apiVersion = apiVersionForReference(item)
				kind, _ = item["kind"].(string)
			case "subject", "subjects":
				// RBAC users/groups are external identities, but a ServiceAccount
				// subject is a navigable Kubernetes object in this namespace.
				if subjectKind, _ := item["kind"].(string); subjectKind == "ServiceAccount" {
					kind = subjectKind
				}
			case "tls":
				if parentKey == "spec" {
					if secretName, ok := item["secretName"].(string); ok && strings.TrimSpace(secretName) != "" {
						add("v1", "Secret", namespace, secretName)
					}
				}
			}
			if key == "persistentVolumeClaim" {
				if value, ok := item["claimName"].(string); ok {
					name, hasName = value, true
				}
			}
			if key == "secret" {
				if value, ok := item["secretName"].(string); ok {
					name, hasName = value, true
				}
			}
			if hasName && kind != "" {
				add(apiVersion, kind, referenceNamespace, name)
			}
			for childKey, child := range item {
				visit(child, childKey, key)
			}
		case []any:
			for _, child := range item {
				visit(child, key, parentKey)
			}
		case string:
			switch key {
			case "serviceAccountName":
				add("v1", "ServiceAccount", namespace, item)
			case "serviceName":
				// StatefulSet serviceName and legacy Ingress serviceName are
				// direct Service dependencies, not loose text matches.
				add("v1", "Service", namespace, item)
			case "nodeName":
				// Pod spec.nodeName references the cluster-scoped Node.
				if parentKey == "spec" {
					add("v1", "Node", clusterScopedReference, item)
				}
			}
		}
	}
	visit(object, "", "")
	return result, truncated
}
