# App of Apps

## Patrón

Una Application raíz (`argo-apps-kind.yml`) apunta al repo GitOps y gestiona todas las demás Applications como manifiestos declarativos. ArgoCD sincroniza ese repo y crea o actualiza cada Application automáticamente.

```
argo-apps-kind.yml
  └── App of Apps (root)
        ├── wave 1: kyverno, mongodb-operator, crossplane
        ├── wave 3: keycloak-secrets, prometheus-stack
        └── wave 4: keycloak, grafana, kargo
```

## Repo GitOps

- URL: `https://gitlab.com/eks-vcluster-platform/gitops-base-platform.git`
- Manifiesto de entrada: `argo-manifests/kind/argo-apps-kind.yml`

## Prerrequisitos antes de aplicar el App of Apps

Estos componentes **no los gestiona ArgoCD** — deben estar instalados y operativos primero:

```
./scripts/02-install-cni-metallb.sh dev
./scripts/05-install-apisix.sh dev
./scripts/03-install-vault.sh dev  →  init + unseal manual  →  ./scripts/04-seed-vault.sh dev
```

Los secrets de Vault deben existir antes de que ArgoCD sincronice wave 3 (`keycloak-secrets`), porque VSO necesita leer de Vault para crear los Kubernetes Secrets que usa Keycloak en wave 4.

## Aplicar el App of Apps

El AppProject debe existir antes que la Application raíz (chicken-and-egg: la Application
referencia el proyecto). Orden correcto:

```bash
# 1. Crear el AppProject (gestionado en gitops-base-platform)
kubectl apply -f gitops/platform/base/argocd-project.yaml --context kind-dev-cluster

# 2. Arrancar la Application raíz
kubectl apply -f argo-manifests/kind/argo-apps-kind.yml --context kind-dev-cluster
```

A partir del paso 2 ArgoCD gestiona todo solo, incluyendo reconciliar el AppProject
si cambia en `gitops/platform/base/argocd-project.yaml`.

## Sync waves

Las waves ordenan el despliegue respetando dependencias:

| Wave | Aplicaciones | Motivo |
|---|---|---|
| 1 | kyverno, mongodb-operator, crossplane | Operators — instalan CRDs que usan el resto |
| 3 | keycloak-secrets, grafana-secrets, prometheus-stack, vcluster-dev | VSO debe estar activo para secrets; vCluster no depende de nada |
| 4 | keycloak-postgres, kargo | keycloak-postgres requiere keycloak-db-secret de wave 3 |
| 5 | keycloak | Requiere secrets + postgres de waves anteriores |
| 6 | grafana | Requiere keycloak + prometheus |

ArgoCD no avanza a la siguiente wave hasta que todos los recursos de la wave actual están `Healthy`.

## Multi-source

Las Applications usan multi-source para separar la chart base del overlay por entorno:

```yaml
sources:
  - repoURL: https://gitlab.com/eks-vcluster-platform/gitops-base-platform.git
    path: platform/base/keycloak
    targetRevision: HEAD
  - repoURL: https://gitlab.com/eks-vcluster-platform/gitops-base-platform.git
    path: platform/overlays/kind/keycloak
    targetRevision: HEAD
    helm:
      valueFiles:
        - $values/platform/overlays/kind/keycloak/values.yaml
```

Esto permite compartir la misma chart base y sobreescribir solo lo necesario por entorno (kind, EKS, etc.) sin duplicar manifiestos.

## AppProject

Todas las Applications pertenecen al proyecto `cloudframe-platform` definido en
`gitops/platform/base/argocd-project.yaml` del repo GitOps. ArgoCD lo gestiona
y reconcilia automáticamente tras el bootstrap inicial.

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: cloudframe-platform
  namespace: argo
spec:
  sourceRepos:
    - '*'
  destinations:
    - namespace: '*'
      server: https://kubernetes.default.svc
    - namespace: '*'
      server: https://vcluster-dev.vcluster-dev.svc.cluster.local:443
  clusterResourceWhitelist:
    - group: '*'
      kind: '*'
```

El AppProject es el perímetro de seguridad de ArgoCD: controla qué repos y qué
clusters/namespaces puede tocar cada conjunto de Applications. Para añadir un nuevo
cluster destino (vcluster-pre, EKS, etc.), añade una entrada en `destinations` en
`gitops/platform/base/argocd-project.yaml`.
