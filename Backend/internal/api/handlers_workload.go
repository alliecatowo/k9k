package api

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/protocol"
)

func (s *Server) handleWorkloadOps(ctx context.Context, request protocol.Request) (any, *operationError) {
	switch request.Operation {
	case protocol.OpRolloutHistory:
		var params RolloutHistoryRequest
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Group, params.Version, params.Resource = strings.TrimSpace(params.Group), strings.TrimSpace(params.Version), strings.TrimSpace(params.Resource)
		params.Namespace, params.Name, params.ExpectedUID = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.Name), strings.TrimSpace(params.ExpectedUID)
		if params.Group != "apps" || params.Version != "v1" || !rolloutHistoryResource(params.Resource) || params.Namespace == "" || params.Name == "" || params.ExpectedUID == "" {
			return nil, invalidParams(errors.New("apps/v1 workload namespace, name, and expectedUID are required"))
		}
		result, historyErr := s.cluster.RolloutHistory(ctx, params)
		if historyErr != nil {
			if errors.Is(historyErr, ErrManifestIdentityMismatch) {
				return nil, &operationError{code: protocol.ErrCodeIdentityMismatch, err: historyErr}
			}
			meta := errorContext{
				Verb: "list", Group: params.Group, Version: params.Version, Resource: params.Resource,
				Namespace: params.Namespace, Name: params.Name, Namespaced: boolPtr(true), AllowStatusResourceOverride: true,
			}
			var actionErr *ResourceActionError
			if errors.As(historyErr, &actionErr) {
				meta = errorContext{
					Verb:       actionErr.Verb,
					Group:      actionErr.Group,
					Version:    actionErr.Version,
					Resource:   actionErr.Resource,
					Namespace:  actionErr.Namespace,
					Name:       actionErr.Name,
					Namespaced: boolPtr(true),
				}
				if meta.Verb == "" {
					meta.Verb = "list"
				}
				if meta.Group == "" {
					meta.Group = params.Group
				}
				if meta.Version == "" {
					meta.Version = params.Version
				}
				if meta.Resource == "" {
					meta.Resource = params.Resource
				}
				if meta.Namespace == "" {
					meta.Namespace = params.Namespace
				}
			}
			return nil, kubeErrorWithContext(historyErr, meta)
		}
		return result, nil
	case protocol.OpNodeDrain:
		var params struct {
			NodeDrainRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Node = strings.TrimSpace(params.Node)
		if params.Node == "" {
			return nil, invalidParams(errors.New("node is required"))
		}
		if !params.IgnoreDaemonSets {
			return nil, invalidParams(errors.New("node draining requires ignoreDaemonSets: true; DaemonSet Pods cannot be evicted"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("node drain requires confirm: true")}
		}
		result, drainErr := s.cluster.DrainNode(ctx, params.NodeDrainRequest)
		if drainErr != nil {
			return nil, kubeErrorWithContext(drainErr, errorContext{Verb: "update", Version: "v1", Resource: "nodes", Name: params.Node, Namespaced: boolPtr(false)})
		}
		return result, nil
	case protocol.OpNodeShellResolve:
		var params struct {
			Node      string `json:"node"`
			Namespace string `json:"namespace"`
			DaemonSet string `json:"daemonSet"`
			Container string `json:"container"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Node = strings.TrimSpace(params.Node)
		params.Namespace = strings.TrimSpace(params.Namespace)
		params.DaemonSet = strings.TrimSpace(params.DaemonSet)
		params.Container = strings.TrimSpace(params.Container)
		if params.Node == "" || params.Namespace == "" || params.DaemonSet == "" || params.Container == "" {
			return nil, invalidParams(errors.New("node, namespace, daemonSet, and container are required for a configured node shell"))
		}
		result, resolveErr := s.cluster.ResolveNodeShell(ctx, params.Node, params.Namespace, params.DaemonSet, params.Container)
		if resolveErr != nil {
			return nil, kubeErrorWithContext(resolveErr, errorContext{Verb: "list", Version: "v1", Resource: "pods", Namespace: params.Namespace, Namespaced: boolPtr(true)})
		}
		return result, nil
	case protocol.OpPodDebug:
		var params struct {
			PodDebugRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace, params.Pod, params.Image = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.Pod), strings.TrimSpace(params.Image)
		if params.Namespace == "" || params.Pod == "" || params.Image == "" {
			return nil, invalidParams(errors.New("namespace, pod, and image are required"))
		}
		if len(params.Image) > 512 || strings.ContainsAny(params.Image, " \t\r\n\x00") {
			return nil, invalidParams(errors.New("image must be at most 512 characters and must not contain whitespace or control characters"))
		}
		if len(params.Command) > 64 {
			return nil, invalidParams(errors.New("command cannot contain more than 64 argv elements"))
		}
		for i, arg := range params.Command {
			if strings.IndexByte(arg, 0) >= 0 {
				return nil, invalidParams(fmt.Errorf("command argument %d contains a NUL byte", i))
			}
		}
		if len(params.Command) == 0 {
			params.Command = []string{"/bin/sh"}
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("ephemeral debug container requires confirm: true")}
		}
		result, debugErr := s.cluster.DebugPod(ctx, params.PodDebugRequest)
		if debugErr != nil {
			return nil, kubeErrorWithContext(debugErr, errorContext{
				Verb: "update", Version: "v1", Resource: "pods", Subresource: "ephemeralcontainers",
				Namespace: params.Namespace, Name: params.Pod, Namespaced: boolPtr(true),
			})
		}
		return result, nil
	case protocol.OpCronJobTrigger:
		var params struct {
			CronJobTriggerRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace, params.CronJob = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.CronJob)
		if params.Namespace == "" || params.CronJob == "" {
			return nil, invalidParams(errors.New("namespace and cronJob are required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("CronJob trigger requires confirm: true")}
		}
		result, triggerErr := s.cluster.TriggerCronJob(ctx, params.CronJobTriggerRequest)
		if triggerErr != nil {
			return nil, kubeErrorWithContext(triggerErr, errorContext{
				Verb: "create", Group: "batch", Version: "v1", Resource: "jobs",
				Namespace: params.Namespace, Namespaced: boolPtr(true),
			})
		}
		return result, nil
	case protocol.OpDeploymentRollback:
		var params struct {
			DeploymentRollbackRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace, params.ReplicaSet, params.ExpectedRSUID = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.ReplicaSet), strings.TrimSpace(params.ExpectedRSUID)
		if params.Namespace == "" || params.ReplicaSet == "" || params.ExpectedRSUID == "" {
			return nil, invalidParams(errors.New("namespace, replicaSet, and expectedRSUID are required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("deployment rollback requires confirm: true")}
		}
		result, rollbackErr := s.cluster.RollbackDeployment(ctx, params.DeploymentRollbackRequest)
		if rollbackErr != nil {
			if errors.Is(rollbackErr, ErrManifestIdentityMismatch) {
				return nil, &operationError{code: protocol.ErrCodeIdentityMismatch, err: rollbackErr}
			}
			meta := errorContext{
				Verb: "update", Group: "apps", Version: "v1", Resource: "deployments",
				Namespace: params.Namespace, Namespaced: boolPtr(true), AllowStatusResourceOverride: true,
			}
			var actionErr *ResourceActionError
			if errors.As(rollbackErr, &actionErr) {
				meta.Verb = actionErr.Verb
				meta.Group = actionErr.Group
				meta.Version = actionErr.Version
				meta.Resource = actionErr.Resource
				meta.Namespace = actionErr.Namespace
				meta.Name = actionErr.Name
			}
			return nil, kubeErrorWithContext(rollbackErr, meta)
		}
		return result, nil
	default:
		return nil, &operationError{code: protocol.ErrCodeUnknownOperation, err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
}

func (s *Server) handleHelmOps(ctx context.Context, request protocol.Request) (any, *operationError) {
	activeContext := s.cluster.ActiveContextName()
	switch request.Operation {
	case protocol.OpHelmHistory:
		var params struct {
			Namespace string `json:"namespace"`
			Release   string `json:"release"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		namespace, release, err := validateHelmHistoryParams(params.Namespace, params.Release)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, historyErr := s.helmHistory(ctx, namespace, release)
		if historyErr != nil {
			return nil, kubeErrorWithContext(historyErr, errorContext{Verb: "list", Version: "v1", Resource: "secrets", Namespace: namespace, Namespaced: boolPtr(namespace != "")})
		}
		return result, nil
	case protocol.OpHelmInspect:
		var params HelmReleaseInspectionRequest
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params, err := validateHelmInspectionParams(params)
		if err != nil {
			if strings.Contains(err.Error(), "acknowledgeSensitive") {
				return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: err}
			}
			return nil, invalidParams(err)
		}
		result, inspectErr := s.helmInspect(ctx, params)
		if inspectErr != nil {
			return nil, kubeErrorWithContext(inspectErr, errorContext{Verb: "get", Version: "v1", Resource: "secrets", Namespace: params.Namespace, Name: params.StorageName, Namespaced: boolPtr(true)})
		}
		return result, nil
	case protocol.OpHelmRepositoryInspect:
		var params struct {
			Document string `json:"document"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		result, inspectErr := inspectHelmRepositoryConfig(params.Document)
		if inspectErr != nil {
			return nil, invalidParams(inspectErr)
		}
		return result, nil
	case protocol.OpHelmRollback:
		var params struct {
			HelmRollbackRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, err := validateHelmRollbackParams(params.HelmRollbackRequest)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("Helm rollback requires confirm: true")}
		}
		if err := s.verifyHelmRollback(ctx, validated); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: protocol.ErrCodeStaleRelease, err: err}
			}
			return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "create", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, rollbackErr := s.cluster.RollbackHelm(ctx, validated)
		if rollbackErr != nil {
			return nil, kubeErrorWithContext(rollbackErr, errorContext{Verb: "create", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		return result, nil
	case protocol.OpHelmUninstall:
		var params struct {
			HelmUninstallRequest
			Confirm          bool   `json:"confirm"`
			ConfirmationText string `json:"confirmationText"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, err := validateHelmUninstallParams(params.HelmUninstallRequest)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm || strings.TrimSpace(params.ConfirmationText) != validated.Release {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("Helm uninstall requires confirm: true and the exact release name in confirmationText")}
		}
		if err := s.verifyHelmCurrentRevision(ctx, validated.Namespace, validated.Release, validated.ExpectedStorageName, validated.ExpectedRevision); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: protocol.ErrCodeStaleRelease, err: err}
			}
			return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, uninstallErr := s.cluster.UninstallHelm(ctx, validated)
		if uninstallErr != nil {
			return nil, kubeErrorWithContext(uninstallErr, errorContext{Verb: "update", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		return result, nil
	case protocol.OpHelmUpgradePlan:
		var params struct {
			HelmUpgradeRequest
			AcknowledgeSensitive bool `json:"acknowledgeSensitive"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, archive, err := validateHelmUpgradeParams(activeContext, params.HelmUpgradeRequest, false)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.AcknowledgeSensitive {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("Helm upgrade planning requires acknowledgeSensitive: true because rendered manifests and values may reveal secrets")}
		}
		if err := s.verifyHelmCurrentRevision(ctx, validated.Namespace, validated.Release, validated.ExpectedStorageName, validated.ExpectedRevision); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: protocol.ErrCodeStaleRelease, err: err}
			}
			return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "create", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, planErr := s.cluster.PlanHelmUpgrade(ctx, validated)
		if planErr != nil {
			return nil, kubeErrorWithContext(planErr, errorContext{Verb: "create", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		result.PlanDigest = helmUpgradeDigest(activeContext, validated, archive)
		return result, nil
	case protocol.OpHelmUpgrade:
		var params struct {
			HelmUpgradeRequest
			Confirm              bool `json:"confirm"`
			AcknowledgeSensitive bool `json:"acknowledgeSensitive"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, _, err := validateHelmUpgradeParams(activeContext, params.HelmUpgradeRequest, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm || !params.AcknowledgeSensitive {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("Helm upgrade requires confirm: true and acknowledgeSensitive: true after reviewing its plan")}
		}
		if err := s.verifyHelmCurrentRevision(ctx, validated.Namespace, validated.Release, validated.ExpectedStorageName, validated.ExpectedRevision); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: protocol.ErrCodeStaleRelease, err: err}
			}
			return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "create", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, upgradeErr := s.cluster.UpgradeHelm(ctx, validated)
		if upgradeErr != nil {
			return nil, kubeErrorWithContext(upgradeErr, errorContext{Verb: "create", Version: "v1", Resource: "secrets", Namespace: validated.Namespace, Namespaced: boolPtr(true)})
		}
		return result, nil
	default:
		return nil, &operationError{code: protocol.ErrCodeUnknownOperation, err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
}

func rolloutHistoryResource(resource string) bool {
	switch resource {
	case "deployments", "statefulsets", "daemonsets", "replicasets":
		return true
	default:
		return false
	}
}
