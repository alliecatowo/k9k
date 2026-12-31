package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/config"
	"github.com/k9k-app/k9k/backend/internal/protocol"
)

func (s *Server) handleContextAndConfig(ctx context.Context, request protocol.Request) (any, *operationError) {
	switch request.Operation {
	case protocol.OpConfigSummary:
		var params struct {
			Directory string `json:"directory"`
		}
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		result, err := config.LoadSummary(params.Directory)
		if err != nil {
			return nil, &operationError{code: protocol.ErrCodeConfigError, err: err}
		}
		return result, nil
	case protocol.OpConfigDocument:
		var params struct {
			Directory string `json:"directory"`
			Name      string `json:"name"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		result, err := config.LoadDocument(params.Directory, params.Name)
		if err != nil {
			return nil, &operationError{code: protocol.ErrCodeConfigError, err: err}
		}
		return result, nil
	case protocol.OpConfigWrite:
		var params struct {
			Directory      string `json:"directory"`
			Name           string `json:"name"`
			ExpectedSHA256 string `json:"expectedSHA256"`
			Content        string `json:"content"`
			Confirm        bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("configuration write requires confirm: true")}
		}
		result, err := config.SaveDocument(params.Directory, params.Name, params.ExpectedSHA256, params.Content)
		if err != nil {
			return nil, &operationError{code: protocol.ErrCodeConfigError, err: err}
		}
		return result, nil
	case protocol.OpKubeconfigStatus:
		result, err := s.cluster.KubeconfigStatus()
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case protocol.OpKubeconfigReload:
		var params KubeconfigReloadRequest
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		params.Path = strings.TrimSpace(params.Path)
		if params.Path != "" && params.UseDefault {
			return nil, invalidParams(errors.New("provide either path or useDefault, not both"))
		}
		result, err := s.reloadKubeconfigWithContext(ctx, params)
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case protocol.OpContextList:
		result, err := s.cluster.Contexts()
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case protocol.OpContextInspect:
		var params struct {
			Name string `json:"name"`
		}
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		result, err := s.cluster.InspectContext(strings.TrimSpace(params.Name))
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case protocol.OpContextSelect:
		var params struct {
			Name string `json:"name"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		if params.Name == "" {
			return nil, invalidParams(errors.New("name is required"))
		}
		if err := s.selectContextWithContext(ctx, params.Name); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"selected": params.Name}, nil
	case protocol.OpContextUpdate:
		var params struct {
			Name      string `json:"name"`
			Namespace string `json:"namespace"`
			Confirm   bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		params.Namespace = strings.TrimSpace(params.Namespace)
		if params.Name == "" {
			return nil, invalidParams(errors.New("context name is required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("kubeconfig context update requires confirm: true")}
		}
		if err := s.cluster.UpdateContextNamespace(params.Name, params.Namespace); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"name": params.Name, "namespace": params.Namespace, "updated": true}, nil
	case protocol.OpContextRename:
		var params struct {
			Name    string `json:"name"`
			NewName string `json:"newName"`
			Confirm bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		params.NewName = strings.TrimSpace(params.NewName)
		if params.Name == "" || params.NewName == "" {
			return nil, invalidParams(errors.New("context name and newName are required"))
		}
		if params.Name == params.NewName {
			return nil, invalidParams(errors.New("new context name must be different"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("kubeconfig context rename requires confirm: true")}
		}
		if err := s.cluster.RenameContext(params.Name, params.NewName); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"name": params.Name, "newName": params.NewName, "renamed": true}, nil
	case protocol.OpContextCopy:
		var params struct {
			Source    string `json:"source"`
			NewName   string `json:"newName"`
			Namespace string `json:"namespace"`
			Confirm   bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Source, params.NewName, params.Namespace = strings.TrimSpace(params.Source), strings.TrimSpace(params.NewName), strings.TrimSpace(params.Namespace)
		if params.Source == "" || params.NewName == "" {
			return nil, invalidParams(errors.New("source and newName are required"))
		}
		if params.Source == params.NewName {
			return nil, invalidParams(errors.New("new context name must be different"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("kubeconfig context copy requires confirm: true")}
		}
		if err := s.cluster.CopyContext(params.Source, params.NewName, params.Namespace); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"source": params.Source, "name": params.NewName, "namespace": params.Namespace, "copied": true}, nil
	case protocol.OpContextDelete:
		var params struct {
			Name    string `json:"name"`
			Confirm bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		if params.Name == "" {
			return nil, invalidParams(errors.New("context name is required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("kubeconfig context deletion requires confirm: true")}
		}
		if err := s.cluster.DeleteContext(params.Name); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"name": params.Name, "deleted": true}, nil
	default:
		return nil, &operationError{code: protocol.ErrCodeUnknownOperation, err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
}
