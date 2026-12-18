// Standalone loopback TLS fake Kubernetes API server used exclusively by local
// integration tests. Zero real clusters, zero real kubeconfig reads.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

func main() {
	shutdown := make(chan struct{})
	var flakyMu sync.Mutex
	failedOnce := map[string]bool{}
	failOnce := func(auth, stage string) bool {
		key := auth + "|" + stage
		flakyMu.Lock()
		defer flakyMu.Unlock()
		if failedOnce[key] {
			return false
		}
		failedOnce[key] = true
		return true
	}
	// The watch-closing persona counts its team-a pod lists and stamps the
	// count into resourceVersion, so tests can see how often K9k relisted.
	var watchClosingMu sync.Mutex
	watchClosingLists := 0
	nextWatchClosingList := func() int {
		watchClosingMu.Lock()
		defer watchClosingMu.Unlock()
		watchClosingLists++
		return watchClosingLists
	}
	// The log-follow persona holds follow=true log requests open until the
	// client disconnects and stamps the number currently held into its team-a
	// pod list resourceVersion, so tests can detect leaked helper log streams.
	var logFollowMu sync.Mutex
	logFollowOpen := 0
	adjustLogFollowOpen := func(delta int) int {
		logFollowMu.Lock()
		defer logFollowMu.Unlock()
		logFollowOpen += delta
		return logFollowOpen
	}

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get("Authorization")
		w.Header().Set("Content-Type", "application/json")

		if auth == "Bearer expired-token" {
			writeStatus(w, http.StatusUnauthorized, "Unauthorized", "Unauthorized: synthetic token expired", "", "", "")
			return
		}
		if r.Method == http.MethodDelete || r.Method == http.MethodPut || r.Method == http.MethodPatch {
			writeStatus(w, http.StatusInternalServerError, "InternalError", "unexpected mutation reached fake API server", "", "", "")
			return
		}
		isRestricted := auth == "Bearer restricted-token"
		isRolloutGetDenied := auth == "Bearer rollout-get-denied-token"
		isFlaky := strings.HasPrefix(auth, "Bearer flaky-token")
		isWatchClosing := auth == "Bearer watch-closing-token"
		isLogFollow := auth == "Bearer log-follow-token"

		switch {
		case r.URL.Path == "/api":
			if isFlaky && failOnce(auth, "discovery") {
				writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 during discovery", "", "", "")
				return
			}
			_, _ = w.Write([]byte(`{"kind":"APIVersions","versions":["v1"]}`))
		case r.URL.Path == "/apis":
			_, _ = w.Write([]byte(`{"kind":"APIGroupList","apiVersion":"v1","groups":[{"name":"apps","versions":[{"groupVersion":"apps/v1","version":"v1"}],"preferredVersion":{"groupVersion":"apps/v1","version":"v1"}}]}`))
		case r.URL.Path == "/api/v1":
			_, _ = w.Write([]byte(`{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"pods","singularName":"pod","namespaced":true,"kind":"Pod","shortNames":["po"],"verbs":["get","list","watch"]},{"name":"namespaces","singularName":"namespace","namespaced":false,"kind":"Namespace","shortNames":["ns"],"verbs":["get","list"]},{"name":"events","singularName":"event","namespaced":true,"kind":"Event","shortNames":["ev"],"verbs":["get","list"]}]}`))
		case r.URL.Path == "/apis/apps/v1":
			_, _ = w.Write([]byte(`{"kind":"APIResourceList","groupVersion":"apps/v1","resources":[{"name":"deployments","singularName":"deployment","namespaced":true,"kind":"Deployment","shortNames":["deploy"],"verbs":["get","list","watch","update","patch"]},{"name":"replicasets","singularName":"replicaset","namespaced":true,"kind":"ReplicaSet","shortNames":["rs"],"verbs":["get","list"]}]}`))

		case r.URL.Path == "/api/v1/namespaces":
			if isRestricted {
				writeStatus(w, http.StatusForbidden, "Forbidden", `namespaces is forbidden: User "restricted" cannot list resource "namespaces" in API group "" at the cluster scope`, "", "namespaces", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"NamespaceList","items":[{"metadata":{"name":"default"}},{"metadata":{"name":"team-a"}}]}`))

		case r.URL.Path == "/api/v1/pods":
			if r.URL.Query().Get("watch") == "true" {
				if isRestricted {
					writeStatus(w, http.StatusForbidden, "Forbidden", `pods is forbidden: User "restricted" cannot watch resource "pods" at cluster scope`, "", "pods", "")
					return
				}
				holdWatch(w, r, shutdown)
				return
			}
			if isRestricted {
				writeStatus(w, http.StatusForbidden, "Forbidden", `pods is forbidden: User "restricted" cannot list resource "pods" in API group "" at the cluster scope`, "", "pods", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"PodList","metadata":{"resourceVersion":"10"},"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1","creationTimestamp":"2026-12-16T00:00:00Z"},"status":{"phase":"Running"}}]}`))

		case r.URL.Path == "/api/v1/namespaces/team-a/pods":
			if r.URL.Query().Get("watch") == "true" {
				if isRestricted {
					writeStatus(w, http.StatusForbidden, "Forbidden", `pods is forbidden: User "restricted" cannot watch resource "pods" in namespace "team-a"`, "", "pods", "")
					return
				}
				if isFlaky && failOnce(auth, "pods-watch") {
					writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 starting pods watch", "", "pods", "")
					return
				}
				if isWatchClosing {
					// Accept the watch, then end it at once with no events,
					// like an API server or proxy dropping the stream.
					w.WriteHeader(http.StatusOK)
					return
				}
				holdWatch(w, r, shutdown)
				return
			}
			if isFlaky && failOnce(auth, "pods-list") {
				writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 listing pods", "", "pods", "")
				return
			}
			if isWatchClosing {
				list := nextWatchClosingList()
				_, _ = fmt.Fprintf(w, `{"apiVersion":"v1","kind":"PodList","metadata":{"resourceVersion":"%d"},"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1","resourceVersion":"%d","creationTimestamp":"2026-12-16T00:00:00Z"},"status":{"phase":"Running"}}]}`, list, list)
				return
			}
			if isLogFollow {
				held := adjustLogFollowOpen(0)
				_, _ = fmt.Fprintf(w, `{"apiVersion":"v1","kind":"PodList","metadata":{"resourceVersion":"11"},"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1","resourceVersion":"%d","creationTimestamp":"2026-12-16T00:00:00Z"},"status":{"phase":"Running"}}]}`, held)
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"PodList","metadata":{"resourceVersion":"11"},"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1","creationTimestamp":"2026-12-16T00:00:00Z"},"status":{"phase":"Running"}}]}`))

		case r.URL.Path == "/api/v1/namespaces/team-a/pods/web-0":
			if isRestricted || isRolloutGetDenied {
				user := "restricted"
				if isRolloutGetDenied {
					user = "rollout-get-denied"
				}
				writeStatus(w, http.StatusForbidden, "Forbidden", fmt.Sprintf(`pods "web-0" is forbidden: User %q cannot get resource "pods" in API group "" in the namespace "team-a"`, user), "", "pods", "web-0")
				return
			}
			if isFlaky && failOnce(auth, "pod-get") {
				writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 reading pod web-0", "", "pods", "web-0")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1","creationTimestamp":"2026-12-16T00:00:00Z"},"spec":{"containers":[{"name":"web","image":"nginx:1.27"}]},"status":{"phase":"Running"}}`))

		case r.URL.Path == "/api/v1/namespaces/team-a/pods/web-0/log":
			if isRestricted {
				writeStatus(w, http.StatusForbidden, "Forbidden", `pods "web-0" is forbidden: User "restricted" cannot get resource "pods/log" in API group "" in the namespace "team-a"`, "", "pods", "web-0")
				return
			}
			if r.URL.Query().Get("previous") == "true" {
				writeStatus(w, http.StatusBadRequest, "BadRequest", `previous terminated container "web" in pod "web-0" not found`, "", "pods", "web-0")
				return
			}
			if isFlaky && failOnce(auth, "logs") {
				writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 opening pod logs", "", "pods", "web-0")
				return
			}
			if isLogFollow && r.URL.Query().Get("follow") == "true" {
				// Delay the response headers so the helper's logs.open is
				// still pending while the client supersedes or abandons it.
				select {
				case <-time.After(time.Second):
				case <-r.Context().Done():
					return
				case <-shutdown:
					return
				}
				adjustLogFollowOpen(1)
				defer adjustLogFollowOpen(-1)
				w.Header().Set("Content-Type", "text/plain")
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte("2026-12-16T00:00:01Z web ready\n"))
				if flusher, ok := w.(http.Flusher); ok {
					flusher.Flush()
				}
				select {
				case <-r.Context().Done():
				case <-shutdown:
				}
				return
			}
			w.Header().Set("Content-Type", "text/plain")
			_, _ = w.Write([]byte("2026-12-16T00:00:01Z web ready\n2026-12-16T00:00:02Z serving\n"))

		case r.URL.Path == "/api/v1/namespaces/team-a/events":
			if isRestricted {
				writeStatus(w, http.StatusForbidden, "Forbidden", `events is forbidden: User "restricted" cannot list resource "events" in API group "" in the namespace "team-a"`, "", "events", "")
				return
			}
			if isFlaky && failOnce(auth, "events") {
				writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 listing events", "", "events", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"EventList","items":[{"metadata":{"name":"ev-1","namespace":"team-a","creationTimestamp":"2026-12-16T00:00:00Z"},"type":"Normal","reason":"Started","message":"Started container web","count":1,"firstTimestamp":"2026-12-16T00:00:00Z","lastTimestamp":"2026-12-16T00:00:01Z"}]}`))

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/deployments":
			if r.URL.Query().Get("watch") == "true" {
				holdWatch(w, r, shutdown)
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"apps/v1","kind":"DeploymentList","metadata":{"resourceVersion":"20"},"items":[{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"team-a","uid":"dep-uid-1","creationTimestamp":"2026-12-16T00:00:00Z","annotations":{"deployment.kubernetes.io/revision":"2"}},"spec":{"replicas":2},"status":{"readyReplicas":2,"updatedReplicas":2,"availableReplicas":2}}]}`))

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/deployments/web":
			if isRolloutGetDenied {
				writeStatus(w, http.StatusForbidden, "Forbidden", `deployments.apps "web" is forbidden: User "rollout-get-denied" cannot get resource "deployments" in API group "apps" in the namespace "team-a"`, "apps", "deployments", "web")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"team-a","uid":"dep-uid-1","creationTimestamp":"2026-12-16T00:00:00Z","annotations":{"deployment.kubernetes.io/revision":"2"}},"spec":{"replicas":2},"status":{"readyReplicas":2,"updatedReplicas":2,"availableReplicas":2}}`))

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/replicasets":
			if isRestricted {
				writeStatus(w, http.StatusForbidden, "Forbidden", `replicasets.apps is forbidden: User "restricted" cannot list resource "replicasets" in API group "apps" in the namespace "team-a"`, "apps", "replicasets", "")
				return
			}
			if isFlaky && failOnce(auth, "rollout") {
				writeStatus(w, http.StatusServiceUnavailable, "ServiceUnavailable", "synthetic transient 503 listing replicasets", "apps", "replicasets", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"apps/v1","kind":"ReplicaSetList","items":[{"metadata":{"name":"web-rev2","namespace":"team-a","uid":"rs-uid-2","creationTimestamp":"2026-12-16T00:05:00Z","annotations":{"deployment.kubernetes.io/revision":"2"},"ownerReferences":[{"apiVersion":"apps/v1","kind":"Deployment","name":"web","uid":"dep-uid-1","controller":true}]},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.27"}]}}},"status":{"replicas":2}},{"metadata":{"name":"web-rev1","namespace":"team-a","uid":"rs-uid-1","creationTimestamp":"2026-12-16T00:00:00Z","annotations":{"deployment.kubernetes.io/revision":"1"},"ownerReferences":[{"apiVersion":"apps/v1","kind":"Deployment","name":"web","uid":"dep-uid-1","controller":true}]},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.26"}]}}},"status":{"replicas":0}}]}`))

		case r.URL.Path == "/apis/metrics.k8s.io/v1beta1/namespaces/team-a/pods/web-0":
			if isRestricted {
				writeStatus(w, http.StatusForbidden, "Forbidden", `pods.metrics.k8s.io "web-0" is forbidden`, "metrics.k8s.io", "pods", "web-0")
				return
			}
			writeStatus(w, http.StatusNotFound, "NotFound", "the server could not find the requested resource", "metrics.k8s.io", "pods", "web-0")

		case r.URL.Path == "/apis/authorization.k8s.io/v1/selfsubjectaccessreviews":
			body, _ := io.ReadAll(r.Body)
			var review struct {
				Spec struct {
					ResourceAttributes struct {
						Verb     string `json:"verb"`
						Resource string `json:"resource"`
						Name     string `json:"name"`
					} `json:"resourceAttributes"`
				} `json:"spec"`
			}
			var verb, resource string
			if err := json.Unmarshal(body, &review); err == nil && review.Spec.ResourceAttributes.Verb != "" {
				verb = review.Spec.ResourceAttributes.Verb
				resource = review.Spec.ResourceAttributes.Resource
			} else {
				// Typed client-go defaults to Kubernetes protobuf encoding;
				// inspect the UTF-8 field values present in the wire payload.
				if bytes.Contains(body, []byte("deployments")) {
					resource = "deployments"
				}
				if bytes.Contains(body, []byte("update")) {
					verb = "update"
				} else if bytes.Contains(body, []byte("patch")) {
					verb = "patch"
				} else if bytes.Contains(body, []byte("delete")) {
					verb = "delete"
				}
			}
			allowed := !isRestricted && !(resource == "deployments" && verb == "update")
			reason := ""
			if !allowed {
				reason = fmt.Sprintf("synthetic policy denies %s on %s", verb, resource)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"apiVersion": "authorization.k8s.io/v1",
				"kind":       "SelfSubjectAccessReview",
				"status": map[string]any{
					"allowed": allowed,
					"denied":  !allowed,
					"reason":  reason,
				},
			})

		default:
			writeStatus(w, http.StatusNotFound, "NotFound", "unexpected path "+r.URL.Path, "", "", "")
		}
	}))
	defer server.Close()

	fmt.Println(server.URL)
	_ = os.Stdout.Sync()

	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Interrupt, syscall.SIGTERM)
	<-signals
	close(shutdown)
	server.CloseClientConnections()
}

func holdWatch(w http.ResponseWriter, r *http.Request, shutdown <-chan struct{}) {
	w.WriteHeader(http.StatusOK)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	select {
	case <-r.Context().Done():
	case <-shutdown:
	}
}

func writeStatus(w http.ResponseWriter, code int, reason, message, group, kind, name string) {
	w.WriteHeader(code)
	payload := map[string]any{
		"kind":       "Status",
		"apiVersion": "v1",
		"status":     "Failure",
		"message":    message,
		"reason":     reason,
		"code":       code,
	}
	if group != "" || kind != "" || name != "" {
		payload["details"] = map[string]any{"group": group, "kind": kind, "name": name}
	}
	_ = json.NewEncoder(w).Encode(payload)
}
