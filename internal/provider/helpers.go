// Copyright (C) 2026 The OpenEverest Contributors
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package provider

import (
	"fmt"
	"maps"

	oecorev1 "github.com/openeverest/openeverest/api/v2/core/v1"
	seaweedv1 "github.com/seaweedfs/seaweedfs-operator/api/v1"
	corev1 "k8s.io/api/core/v1"
)

// OpenEverest exposes Type, Annotations, and LoadBalancerSourceRanges.
// Only S3 supports service exposure today. LoadBalancerSourceRanges has no operator field, so it is rejected.
func validateService(component string, svc *oecorev1.Service) error {
	if svc == nil {
		return nil
	}

	switch svc.Type {
	case "", corev1.ServiceTypeClusterIP, corev1.ServiceTypeNodePort, corev1.ServiceTypeLoadBalancer:
		// ok - operator CRD type is an unvalidated string; we restrict here
	default:
		// ExternalName would be passed through by the operator with no ExternalName
		// hostname field, producing an invalid Service.
		return fmt.Errorf("%q component: unsupported service type %q (must be ClusterIP, NodePort, or LoadBalancer)", component, svc.Type)
	}

	if len(svc.LoadBalancerSourceRanges) > 0 {
		return fmt.Errorf("%q component: loadBalancerSourceRanges is not supported", component)
	}

	return nil
}

// validateNoService rejects non-default service exposure on components that
// do not support it. Only S3 can be exposed today; other components silently
// ignore Service, which would mislead users into thinking they exposed something.
func validateNoService(component string, comp oecorev1.ComponentSpec) error {
	if !isDefaultInClusterService(comp.Service) {
		return fmt.Errorf("%q component: service exposure is not supported, only s3 can be exposed", component)
	}
	return nil
}

// isDefaultInClusterService is true when the Instance service is unset or is
// the no-op ClusterIP default (no annotations, no loadBalancerSourceRanges).
func isDefaultInClusterService(svc *oecorev1.Service) bool {
	if svc == nil {
		return true
	}
	if len(svc.Annotations) > 0 || len(svc.LoadBalancerSourceRanges) > 0 {
		return false
	}
	return svc.Type == "" || svc.Type == corev1.ServiceTypeClusterIP
}

// buildServiceSpec maps OpenEverest ComponentSpec.Service onto the operator
// ServiceSpec for the S3 gateway. Returns nil for the default ClusterIP case so
// the operator keeps its own defaults.
//
// Limitation: seaweedfs-operator CreateOrUpdateService merges annotations into
// the existing Service and never deletes keys. Removing an annotation from the
// Instance (or switching LoadBalancer -> ClusterIP) can leave stale cloud LB
// annotations behind until they are cleaned up out-of-band.
// Issue tracked here: https://github.com/seaweedfs/seaweedfs-operator/issues/403
func buildServiceSpec(svc *oecorev1.Service) *seaweedv1.ServiceSpec {
	if isDefaultInClusterService(svc) {
		return nil
	}

	serviceType := corev1.ServiceTypeClusterIP
	if svc != nil && svc.Type != "" {
		serviceType = svc.Type
	}
	spec := &seaweedv1.ServiceSpec{
		Type: serviceType,
	}

	if svc != nil && len(svc.Annotations) > 0 {
		spec.Annotations = make(map[string]string, len(svc.Annotations))
		maps.Copy(spec.Annotations, svc.Annotations)
	}

	return spec
}

func buildPersistenceSpec(storage *oecorev1.Storage) *seaweedv1.PersistenceSpec {
	if storage == nil || storage.Size.IsZero() {
		return nil
	}

	persistence := &seaweedv1.PersistenceSpec{
		Enabled: true,
		Resources: corev1.VolumeResourceRequirements{
			Requests: corev1.ResourceList{
				corev1.ResourceStorage: storage.Size,
			},
		},
	}
	if storage.StorageClass != nil && *storage.StorageClass != "" {
		persistence.StorageClassName = storage.StorageClass
	}
	return persistence
}
