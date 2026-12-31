package kube

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"sort"
	"sync"

	"github.com/k9k-app/k9k/backend/internal/api"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/portforward"
	"k8s.io/client-go/tools/remotecommand"
	"k8s.io/client-go/transport/spdy"
)

func (c *Cluster) PodLogs(ctx context.Context, request api.PodLogRequest) (io.ReadCloser, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return nil, api.ErrNoActiveContext
	}
	options := &corev1.PodLogOptions{
		Container: request.Container, Previous: request.Previous, Follow: request.Follow, Timestamps: request.Timestamps,
		TailLines: &request.TailLines, LimitBytes: &request.LimitBytes,
	}
	if request.SinceSeconds > 0 {
		options.SinceSeconds = &request.SinceSeconds
	}
	return typed.CoreV1().Pods(request.Namespace).GetLogs(request.Pod, options).Stream(ctx)
}

func (c *Cluster) PodExec(ctx context.Context, request api.PodExecRequest, streams api.PodExecStreams) error {
	c.mu.RLock()
	typed := c.typed
	var restConfig *rest.Config
	if c.rest != nil {
		restConfig = rest.CopyConfig(c.rest)
	}
	c.mu.RUnlock()
	if typed == nil || restConfig == nil {
		return api.ErrNoActiveContext
	}

	endpointRequest := typed.CoreV1().RESTClient().Post().
		Namespace(request.Namespace).
		Resource("pods").
		Name(request.Pod)
	if request.Attach {
		options := &corev1.PodAttachOptions{Container: request.Container, Stdin: request.Stdin, Stdout: streams.Stdout != nil, Stderr: streams.Stderr != nil && !request.TTY, TTY: request.TTY}
		endpointRequest = endpointRequest.SubResource("attach").VersionedParams(options, scheme.ParameterCodec)
	} else {
		options := &corev1.PodExecOptions{Container: request.Container, Command: append([]string(nil), request.Command...), Stdin: request.Stdin, Stdout: streams.Stdout != nil, Stderr: streams.Stderr != nil && !request.TTY, TTY: request.TTY}
		endpointRequest = endpointRequest.SubResource("exec").VersionedParams(options, scheme.ParameterCodec)
	}
	endpoint := endpointRequest.URL()
	executor, err := remotecommand.NewSPDYExecutor(restConfig, http.MethodPost, endpoint)
	if err != nil {
		return fmt.Errorf("create pod exec transport: %w", err)
	}
	return executor.StreamWithContext(ctx, remotecommand.StreamOptions{
		Stdin: streams.Stdin, Stdout: streams.Stdout, Stderr: streams.Stderr,
		Tty: request.TTY, TerminalSizeQueue: streams.TerminalSizeQueue,
	})
}

func (c *Cluster) PortForward(ctx context.Context, request api.PortForwardRequest, onReady func(api.PortForwardBinding)) error {
	c.mu.RLock()
	typed := c.typed
	var restConfig *rest.Config
	if c.rest != nil {
		restConfig = rest.CopyConfig(c.rest)
	}
	c.mu.RUnlock()
	if typed == nil || restConfig == nil {
		return api.ErrNoActiveContext
	}

	transport, upgrader, err := spdy.RoundTripperFor(restConfig)
	if err != nil {
		return fmt.Errorf("build port-forward transport: %w", err)
	}
	endpoint := typed.CoreV1().RESTClient().Post().
		Namespace(request.Namespace).
		Resource("pods").
		Name(request.Pod).
		SubResource("portforward").
		URL()
	ctxTransport := contextRoundTripper{ctx: ctx, base: transport}
	dialer := spdy.NewDialer(upgrader, &http.Client{Transport: ctxTransport}, http.MethodPost, endpoint)

	stop := make(chan struct{})
	forwardDone := make(chan struct{})
	var stopOnce sync.Once
	closeStop := func() { stopOnce.Do(func() { close(stop) }) }
	go func() {
		select {
		case <-ctx.Done():
			closeStop()
		case <-forwardDone:
		}
	}()

	ready := make(chan struct{})
	portSpec := fmt.Sprintf("%d:%d", request.LocalPort, request.RemotePort)
	forwarder, err := portforward.NewOnAddresses(dialer, []string{request.LocalAddress}, []string{portSpec}, stop, ready, io.Discard, io.Discard)
	if err != nil {
		close(forwardDone)
		return fmt.Errorf("create port forward: %w", err)
	}

	var readyOnce sync.Once
	go func() {
		select {
		case <-ready:
			ports, portsErr := forwarder.GetPorts()
			if portsErr != nil || len(ports) != 1 {
				return
			}
			readyOnce.Do(func() {
				onReady(api.PortForwardBinding{
					Namespace: request.Namespace, Pod: request.Pod, LocalAddress: request.LocalAddress,
					LocalPort: int(ports[0].Local), RemotePort: int(ports[0].Remote),
				})
			})
		case <-forwardDone:
			return
		}
	}()
	err = forwarder.ForwardPorts()
	close(forwardDone)
	return err
}

const maxServiceForwardPodScan = 200

// ResolveServiceForward selects a single healthy, non-terminating backing Pod
// and resolves the numeric or named targetPort for a Service port forward
// without requiring clients to fetch an unpaginated Pod list.
func (c *Cluster) ResolveServiceForward(ctx context.Context, namespace, name string, servicePort int) (api.ServiceForwardTarget, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.ServiceForwardTarget{}, api.ErrNoActiveContext
	}
	service, err := typed.CoreV1().Services(namespace).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		return api.ServiceForwardTarget{}, &api.ResourceActionError{
			Verb: "get", Group: "", Version: "v1", Resource: "services",
			Namespace: namespace, Name: name, Err: err,
		}
	}
	if len(service.Spec.Selector) == 0 {
		return api.ServiceForwardTarget{}, fmt.Errorf("service %s/%s has no Pod selector", namespace, name)
	}
	selector := labels.SelectorFromSet(service.Spec.Selector).String()
	pods, err := typed.CoreV1().Pods(namespace).List(ctx, metav1.ListOptions{
		LabelSelector: selector,
		Limit:         maxServiceForwardPodScan,
	})
	if err != nil {
		return api.ServiceForwardTarget{}, &api.ResourceActionError{
			Verb: "list", Group: "", Version: "v1", Resource: "pods",
			Namespace: namespace, Err: err,
		}
	}
	candidates := make([]corev1.Pod, 0, len(pods.Items))
	for _, pod := range pods.Items {
		if pod.DeletionTimestamp != nil || pod.Status.Phase != corev1.PodRunning {
			continue
		}
		candidates = append(candidates, pod)
	}
	if len(candidates) == 0 {
		return api.ServiceForwardTarget{}, fmt.Errorf("service %s/%s has no running, non-terminating backing Pods", namespace, name)
	}
	// Prefer Ready Pods deterministically by name.
	sort.Slice(candidates, func(i, j int) bool {
		ri, rj := isPodReady(&candidates[i]), isPodReady(&candidates[j])
		if ri != rj {
			return ri
		}
		return candidates[i].Name < candidates[j].Name
	})
	targetPod := candidates[0]
	targetPort := servicePort
	for _, sp := range service.Spec.Ports {
		if int(sp.Port) == servicePort {
			switch sp.TargetPort.Type {
			case intstr.Int:
				if sp.TargetPort.IntVal > 0 {
					targetPort = int(sp.TargetPort.IntVal)
				}
			case intstr.String:
				if sp.TargetPort.StrVal != "" {
					resolved, ok := resolveNamedContainerPort(&targetPod, sp.TargetPort.StrVal)
					if !ok {
						return api.ServiceForwardTarget{}, fmt.Errorf("pod %s/%s does not declare container port named %q", namespace, targetPod.Name, sp.TargetPort.StrVal)
					}
					targetPort = resolved
				}
			}
			break
		}
	}
	if targetPort < 1 || targetPort > 65535 {
		return api.ServiceForwardTarget{}, fmt.Errorf("resolved target port %d is out of range", targetPort)
	}
	return api.ServiceForwardTarget{
		Namespace:   namespace,
		Service:     name,
		Pod:         targetPod.Name,
		ServicePort: servicePort,
		TargetPort:  targetPort,
	}, nil
}

func isPodReady(pod *corev1.Pod) bool {
	for _, cond := range pod.Status.Conditions {
		if cond.Type == corev1.PodReady && cond.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}

func resolveNamedContainerPort(pod *corev1.Pod, portName string) (int, bool) {
	for _, container := range pod.Spec.Containers {
		for _, port := range container.Ports {
			if port.Name == portName && port.ContainerPort > 0 {
				return int(port.ContainerPort), true
			}
		}
	}
	return 0, false
}
