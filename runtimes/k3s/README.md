# k3s 런타임

Orbit 앱을 EC2 한 대 위 k3s 단일 노드에서 띄우는 코드. 앱 설정과 이미지 태그는 이 폴더가 아니라 레포 루트 `envs/<env>/`에 있다.

| 경로 | 내용 |
| --- | --- |
| `charts/orbit-server/` | 앱 차트. `values-dev.yaml`은 k3s에만 해당하는 값(교체 방식 · 호스트 · ServiceMonitor · Swagger 인증) |
| `argocd/` | Argo CD 설치 값, 루트 앱, Application 정의 |
| `platform/` | 클러스터 공통 구성과 exporter · Alloy 값 |
| `scripts/` | k3s 설치, Argo CD 설치, 공개 라우트 적용, kps 전환 정리(한 번만 쓴 것) |

이 폴더 안 파일의 주석에 나오는 `argocd/` · `platform/` · `scripts/<k3s 스크립트>` 경로는 이 폴더 기준이다. `scripts/put-params.sh` · `scripts/db-users.sh`는 레포 루트에 있는 공통 스크립트다.

명령은 레포 루트에서 실행한다.

```bash
chart=runtimes/k3s/charts/orbit-server
helm template orbit-server $chart -f $chart/values-dev.yaml -f envs/dev/app.yaml -f envs/dev/release.yaml
```

## 폴더를 옮긴 PR을 머지한 뒤: 루트 앱 다시 적용

루트 앱(`root-dev`)은 설치 스크립트가 손으로 한 번 건 것이라 Git이 바뀌어도 자기 경로를 스스로 고치지 못한다. 머지 직후 한 번 다시 적용한다.

```bash
# AWS_PROFILE=orbit-admin, KUBECONFIG=~/.kube/orbit-dev.yaml (SSM 터널), main을 pull한 상태
kubectl apply -f runtimes/k3s/argocd/root-dev.yaml
kubectl -n argocd get applications
```

머지부터 적용까지 앱들에 ComparisonError가 보일 수 있다. 매니페스트를 만들지 못한 상태라 떠 있는 워크로드는 지워지지 않는다. 적용하면 루트 앱이 자식 Application의 경로를 새 위치로 바꾸고, 모두 Synced · Healthy가 되면 끝이다.

## compose에서 k3s로 되돌리기

노드를 새로 만들고 빈 클러스터를 처음부터 올린다(etcd 스냅샷 복원 아님). Redis의 로그인 상태는 사라진다. Argo CD 비밀 값 · 배포 키 · 웹훅은 compose 런타임에서도 남겨 두어 다시 등록하지 않는다. 탄력적 IP가 같아 Supabase 허용 목록과 origin 레코드는 그대로다.

전환하는 동안 앱이 내려가므로 Grafana Cloud에서 "orbit-server 다운"에 사일런스를 건다.

1. `terraform/envs/dev/terraform.tfvars`를 `runtime = "k3s"`로 바꿔 main에 올리고 `terraform plan` · `apply`. 노드가 교체되고(t4g.medium · 40GB) Argo CD CloudFront · `argocd.dev` 레코드 · etcd 스냅샷 권한이 다시 생긴다. CloudFront는 배포에 몇 분 걸린다
2. 노드에 SSM Session Manager로 들어가 k3s 설치 (`K3S_VERSION`은 마지막에 쓰던 값 이상)
   ```bash
   sudo apt-get install -y git && git clone https://github.com/dino-product/infra.git /tmp/infra
   sudo K3S_VERSION=v1.36.5+k3s1 bash /tmp/infra/runtimes/k3s/scripts/install-k3s.sh dev
   ```
3. 여기부터는 관리자 로컬에서 실행한다(노드 역할에는 `/orbit/shared` 권한이 없다). `AWS_PROFILE=orbit-admin`, 새 노드의 kubeconfig로 `KUBECONFIG=~/.kube/orbit-dev.yaml`(SSM 터널). 노드가 새로 만들어졌으므로 kubeconfig를 다시 받는다
4. 빈 클러스터에는 Argo CD 설치가 필요로 하는 CRD가 아직 없다 → 먼저 넣는다 (External Secrets는 나중에 Argo CD 앱이 같은 릴리스 이름으로 넘겨받는다)
   ```bash
   kubectl apply --server-side -f runtimes/k3s/platform/crds/
   helm upgrade --install external-secrets external-secrets --repo https://charts.external-secrets.io --version 2.12.0 \
     -n external-secrets --create-namespace -f runtimes/k3s/platform/eso-values.yaml --wait
   kubectl apply -f runtimes/k3s/platform/cluster-secret-store.yaml
   ```
5. `bash runtimes/k3s/scripts/install-argocd.sh`
6. `bash runtimes/k3s/scripts/apply-edge.sh dev`
7. 확인: `kubectl -n argocd get applications`가 모두 Synced · Healthy, `https://dev-api.orbi-t.com`과 `https://argocd.dev.orbi-t.com` 응답, Grafana에 지표가 들어오면 사일런스 해제

4번 순서는 빈 클러스터에서 실제로 돌려 보지 않았다. 처음 되돌릴 때 막히면 이 문서를 고친다.
