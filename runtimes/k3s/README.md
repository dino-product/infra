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
