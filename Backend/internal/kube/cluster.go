package kube

import (
	"errors"
	"fmt"
	"strings"
	"sync"

	"github.com/k9k-app/k9k/backend/internal/api"
	"k8s.io/client-go/discovery"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	metricsclient "k8s.io/metrics/pkg/client/clientset/versioned/typed/metrics/v1beta1"
)

// Cluster centralizes client-go semantics; Swift never parses kubeconfig or speaks to the API server.
type Cluster struct {
	mu                sync.RWMutex
	kubeconfigWriteMu sync.Mutex
	reloadGen         uint64
	context           string
	source            string
	rules             *clientcmd.ClientConfigLoadingRules
	config            clientcmd.ClientConfig
	rest              *rest.Config
	dynamic           dynamic.Interface
	typed             kubernetes.Interface
	discovery         discovery.DiscoveryInterface
	metrics           metricsclient.MetricsV1beta1Interface
}

func New() (*Cluster, error) {
	rules, source := defaultLoadingRules()
	c := &Cluster{rules: rules, source: source}
	// A missing/invalid current context must not prevent the GUI from opening:
	// kubeconfig.status and context.list remain usable so the user can select
	// a valid context or reload kubeconfig later.
	_ = c.reload("")
	return c, nil
}

// ActiveContextName returns a stable identifier for the currently selected
// kubeconfig context/cluster, used to scope Helm upgrade plan digests to a
// single target cluster.
func (c *Cluster) ActiveContextName() string {
	c.mu.RLock()
	selected := c.context
	cfg := c.config
	c.mu.RUnlock()
	if selected != "" {
		return selected
	}
	if cfg != nil {
		if raw, err := cfg.RawConfig(); err == nil {
			return strings.TrimSpace(raw.CurrentContext)
		}
	}
	return ""
}

func (c *Cluster) reload(selected string) error {
	overrides := &clientcmd.ConfigOverrides{CurrentContext: selected}
	config := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(cloneLoadingRules(c.rules), overrides)
	raw, rawErr := config.RawConfig()
	if rawErr == nil {
		effectiveContext := strings.TrimSpace(selected)
		if effectiveContext == "" {
			effectiveContext = strings.TrimSpace(raw.CurrentContext)
		}
		if effectiveContext != "" {
			structural := contextStructuralDiagnostics(&raw, effectiveContext)
			if hasErrorDiagnostic(structural) {
				if c.config == nil {
					c.config, c.context = config, ""
				}
				return fmt.Errorf("%w: %s", api.ErrContextInvalid, joinErrorDiagnosticMessages(structural))
			}
			if isDisposableOnlyMode() {
				if dispErr := validateDisposableClientConfig(&raw, effectiveContext, nil); dispErr != nil {
					if c.config == nil {
						c.config, c.context = config, ""
					}
					return dispErr
				}
			}
		}
	}
	restConfig, err := config.ClientConfig()
	if err != nil {
		if c.config == nil {
			c.config, c.context = config, ""
		}
		sanitized := redactSensitiveDiagnosticText(err.Error())
		if selected != "" {
			if sanitized == "" {
				return api.ErrContextInvalid
			}
			return fmt.Errorf("%w: %s", api.ErrContextInvalid, sanitized)
		}
		if sanitized != "" {
			return errors.New(sanitized)
		}
		return err
	}
	if isDisposableOnlyMode() {
		if rawErr != nil {
			if c.config == nil {
				c.config, c.context = config, ""
			}
			return fmt.Errorf("%w: %s", api.ErrContextInvalid, redactSensitiveDiagnosticText(rawErr.Error()))
		}
		if dispErr := validateDisposableClientConfig(&raw, selected, restConfig); dispErr != nil {
			if c.config == nil {
				c.config, c.context = config, ""
			}
			return dispErr
		}
	}
	wrapClientErr := func(err error) error {
		msg := redactSensitiveDiagnosticText(err.Error())
		if msg == "" {
			return api.ErrContextInvalid
		}
		return fmt.Errorf("%w: %s", api.ErrContextInvalid, msg)
	}
	dyn, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return wrapClientErr(err)
	}
	typed, err := kubernetes.NewForConfig(restConfig)
	if err != nil {
		return wrapClientErr(err)
	}
	disc, err := discovery.NewDiscoveryClientForConfig(restConfig)
	if err != nil {
		return wrapClientErr(err)
	}
	metricClient, err := metricsclient.NewForConfig(restConfig)
	if err != nil {
		return wrapClientErr(err)
	}
	// Do not publish a partial replacement. A kubeconfig context with an invalid
	// cluster/auth reference must never make the UI show that context while
	// requests still use clients for the previous cluster.
	c.config, c.context = config, selected
	c.rest, c.dynamic, c.typed, c.discovery, c.metrics = restConfig, dyn, typed, disc, metricClient
	c.reloadGen++
	return nil
}

func (c *Cluster) resource(gvr schemaResource, namespace string, namespaced bool) (dynamic.ResourceInterface, error) {
	c.mu.RLock()
	dyn := c.dynamic
	c.mu.RUnlock()
	if dyn == nil {
		return nil, api.ErrNoActiveContext
	}
	r := dyn.Resource(gvr)
	if namespaced {
		return r.Namespace(namespace), nil
	}
	return r, nil
}
