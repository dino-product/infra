# Orbit infra

Orbit 백엔드([dino-product/server](https://github.com/dino-product/server))를 띄우는 인프라 코드. Terraform · 환경별 앱 정의(`envs/`) · 런타임(`runtimes/`: 지금 쓰는 docker compose, 보존해 둔 k3s)이 여기 있다.

> **EC2 한 대 위 docker compose로 dev를 띄우고, 관측은 Grafana Cloud, 배포는 노드가 이 레포를 당겨서 한다.**
>
> - **요청**: CloudFront(TLS) → 노드(Traefik) → orbit-server → Supabase(PostgreSQL) · Redis
> - **배포**: develop 머지 → 이미지 ECR push → 이 레포에 태그 커밋 → 노드의 타이머가 1분 안에 당겨 배포
> - **관측**: Alloy가 지표 · 로그를 Grafana Cloud로 보내고, 알림은 Slack으로
> - **비용**: dev 월 약 $22. prod는 아직 없음
>
> 2026-12-04에 k3s + Argo CD에서 옮겼다(지원금 종료에 따른 비용 절감). k3s 구성은 `runtimes/k3s/`에 남아 있고 Terraform `runtime` 값으로 되돌린다.

접속 방법 · 권한 · 운영 절차 · 알림 대응은 팀 내부 문서에 있다.

## 기술 스택

| 영역 | 사용 |
| --- | --- |
| 클라우드 | AWS 서울 리전: EC2 (Graviton t4g), CloudFront, Route 53, ECR, S3, Parameter Store, IAM Identity Center |
| DB | Supabase PostgreSQL 17 (서울 리전, 무료 Nano). 세션 풀러로 접속 |
| 실행 | Docker Compose (EC2 한 대). k3s · Helm 구성은 보존 |
| 배포 | GitHub Actions (OIDC), 노드의 pull 배포 (systemd 타이머 + `sync.sh`) |
| 비밀 값 | Parameter Store → 배포 때 노드에서 env 파일로 |
| 관측 | Grafana Alloy, Grafana Cloud (Prometheus · Loki · Alerting), Slack |
| IaC | Terraform (S3 state) |

## 아키텍처

<details>
<summary><b>전체 구조 (k3s 런타임 때)</b></summary>

![전체 구조](docs/architecture/overview.png)

</details>

> 그림은 k3s 런타임 때의 것이다. 지금(compose)의 흐름은 각 목록을 따른다. 웹 배포 흐름은 런타임과 무관하다.

<details>
<summary><b>요청 흐름</b>: 앱 · 웹 → CloudFront → 노드(Traefik) → orbit-server</summary>

1. **API 도메인**: Route 53 별칭 레코드 → CloudFront
2. **CloudFront**: TLS 종료, 캐시 없음, 원본 확인용 헤더를 붙여 노드로
3. **노드 보안 그룹**: CloudFront에서 오는 요청만 받는다
4. **Traefik**: Host와 원본 헤더를 확인하고 라우팅
5. **orbit-server**: 인증 확인 → Redis → DB(Supabase). 진행 보드는 캐시 전용 Redis(`redis-cache`, allkeys-lru)를 먼저 보고, 없으면 DB에서 만든다

</details>

<details>
<summary><b>배포 흐름</b>: develop 머지 → 이미지 → 이 레포에 태그 커밋 → 노드가 당겨서 배포</summary>

1. **develop 머지**: server 레포 배포 워크플로 시작
2. **빌드**: OIDC로 AWS 역할을 받아 arm64 이미지를 ECR에 커밋 SHA 태그로 push
3. **태그 커밋**: 이 레포 `envs/dev/release.yaml`의 `image.tag`를 바꿔 커밋
4. **감지**: 노드의 `orbit-sync.timer`가 1분마다 main을 받아 `envs/dev/` · `runtimes/compose/`가 바뀌었는지 본다
5. **설정 만들기**: `render-env.sh`가 앱 정의와 Parameter Store 값으로 env 파일을 만든다
6. **이미지 받기**: 노드 역할로 ECR에서 pull
7. **교체**: `docker compose up` → Flyway 마이그레이션 → readiness → 트래픽 수신 (교체하는 동안 잠시 끊긴다)
8. **결과**: 성공 · 실패를 Slack으로. 180초 안에 정상이 안 되면 마지막 성공 이미지로 되돌린다

</details>

<details>
<summary><b>웹 배포 흐름</b>: web 레포 develop 머지 → 빌드 → S3 → CloudFront (main 은 prod)</summary>

사무실 웹(dino-product/web, Vite SPA)은 정적 파일이라 클러스터를 거치지 않는다. 환경마다 `modules/web-site` 하나: dev 는 `dev.orbi-t.com`(develop), prod 는 `orbi-t.com`(main, `www` 는 301). prod 배포는 prod API 가 뜰 때까지 web 레포 변수 `DEPLOY_PROD` 로 꺼 둔다

1. **develop 머지**: web 레포 `deploy-dev` 워크플로 시작 (main 은 `deploy-prod`)
2. **빌드**: `VITE_API_BASE_URL=https://dev-api.orbi-t.com` 으로 빌드 (API 는 교차 출처 → 서버 `CORS_ALLOWED_ORIGIN_PATTERNS` 에 웹 주소가 있다)
3. **올리기**: OIDC 역할 `gh-web-dev` 로 S3 버킷 `orbit-web-dev-<계정>` 에 동기화. `assets/` 는 1년 immutable, `index.html` 은 no-cache
4. **무효화**: CloudFront(OAC 로 버킷을 읽음) 의 `index.html` 만 무효화. 없는 경로(403/404) 는 `index.html` 로 돌려 라우터가 처리
5. **응답 헤더**: HSTS · nosniff · `X-Frame-Options: DENY` · Referrer-Policy · Permissions-Policy · CSP(스크립트는 자기 출처만, 연결은 API 와 사진 버킷만). 카카오 SDK 등 외부 스크립트는 모듈 `extra_script_src` 에 더한다

</details>

<details>
<summary><b>관측 흐름</b>: Alloy → Grafana Cloud → Slack</summary>

1. **지표 수집**: Alloy가 60초마다 앱 · node-exporter · 내장 cAdvisor를 긁는다
2. **로그 수집**: Docker 소켓으로 컨테이너 로그를 읽고(수집기 자신 제외), 이메일 · 전화번호 · 토큰은 보내기 전에 가린다
3. **전송**: 지표(원격 쓰기)와 로그를 Grafana Cloud로. 무료 한도 안
4. **알림**: 다운 · 5xx(503 제외) · p95 · 메모리 · 디스크 · 실시간(SSE) · 포화 징후(OOM · DB 커넥션 대기 · 노드 CPU · 의도한 거절 503) 규칙 → Slack. 다운 규칙은 지표가 끊겨도 울린다 (노드가 죽으면 Alloy도 같이 죽기 때문). 쿠버네티스 · Argo CD 기반 규칙과 패널은 값이 없다 (runtimes/compose/README.md)

</details>

## 레포 구조

앱 정의(무엇을 띄우나, `envs/`)와 런타임(어떻게 띄우나, `runtimes/`)을 나눈다.

```text
envs/
  dev/release.yaml dev에 배포할 이미지 태그. server CI가 커밋한다
  dev/app.yaml     dev 앱 설정: 공개 주소 · SSM 키 목록 · extraEnv · javaOpts · Spring 프로필 · 캐시 Redis
runtimes/
  compose/         docker compose 런타임 (runtimes/compose/README.md). 지금 dev
  k3s/             k3s 런타임 (runtimes/k3s/README.md). 지금은 쓰지 않고 보존
    charts/orbit-server/  앱 차트. values-dev.yaml은 k3s에만 해당하는 값
    argocd/
      values.yaml      Argo CD 설치 값
      root-dev.yaml    루트 앱 (App of Apps)
      apps/dev/        external-secrets · monitoring-crds · platform · node-exporter · kube-state-metrics · alloy · orbit-server
    platform/          클러스터 공통 구성: External Secrets · ServiceMonitor CRD(crds/) · exporter 값 · Alloy(kubelet · etcd는 Alloy가 노드를 찾아 직접 긁는다)
    scripts/           k3s · Argo CD 설치, 공개 라우트 적용
terraform/
  shared/          계정 공통: VPC · ECR · DNS · 인증서 · SSO · Grafana Cloud
  envs/dev/        dev 노드(runtime = k3s | compose, terraform.tfvars) · CloudFront · IAM · Argo CD 비밀 값 · 사무실 웹(web.tf)
  envs/prod/       prod 준비 코드 (노드 · 클러스터 없음) · 사무실 웹(web.tf, 배포는 꺼 둠)
  modules/node/    EC2 노드 모듈
  modules/media-bucket/  사진 버킷 모듈 (업로드 구역 · 보관 상한 · 삭제는 태그 + 수명 주기)
  modules/web-site/      사무실 웹 모듈 (비공개 S3 + OAC CloudFront + 보안 헤더 + 배포용 OIDC 역할)
scripts/           런타임과 무관한 공통 스크립트: 비밀 값 등록 · DB 역할
.github/workflows/lint.yml  차트 · compose · 스크립트 검사
```

- `main`에 올라간 `envs/dev/` · `runtimes/compose/`는 dev 노드가 1분 안에 반영한다
- `terraform/`은 사람이 `plan` · `apply`로 적용한다

## 설계 결정

| 영역 | 선택 | 대안과 고르지 않은 이유 |
| --- | --- | --- |
| 컴퓨팅 | EC2 한 대(t4g.small) 위 docker compose (2026-12-04) | k3s 단일 노드 (2026-12-04까지 사용. 자동 복구 · 선언적 관리는 낫지만 k3s · etcd · Argo CD가 메모리를 써 4GiB가 필요), EKS (컨트롤 플레인만 월 약 $73), ECS Fargate |
| 진입점 | CloudFront + 탄력적 IP + Traefik | ALB (고정비 월 약 $20), 노드 직접 공개 (TLS · 엣지 보호 없음) |
| DB | Supabase 무료 프로젝트 (PostgreSQL 17). 세션 풀러(IPv4, 5432)로 접속하고, dev 노드 IP에서 오는 접속만 받는다. Data API는 끈다 (2026-11-30 RDS에서 옮김) | RDS db.t4g.micro (월 약 $21, 2026-11-30까지 사용), 클러스터 안 PostgreSQL (백업 직접 운영). Supabase 직접 연결은 IPv6 전용이라 VPC(IPv4)에서 못 쓰고, 트랜잭션 풀러(6543)는 JPA · Flyway의 세션 상태와 안 맞는다 |
| 관측 | Grafana Cloud 무료 + Alloy + exporter 2개 | 클러스터 안 Prometheus · Grafana · Loki (노드 메모리 약 1.2GiB), 모니터링 전용 노드 (월 $15), CloudWatch (수집량 과금, 월 약 $190 추정). kube-prometheus-stack 차트는 CRD 10개 · 렌더링 부담이 커서 exporter만 따로 설치 (2026-10-28) |
| 배포 | 노드의 pull 배포(타이머) + CI가 이 레포에 태그 커밋 | Actions → SSM으로 밀어 넣기 (노드가 Git과 어긋나도 모름), Argo CD (k3s 때 사용. compose에는 해당 없음) |

## 비용과 용량

dev 기준, 서울 리전 온디맨드 월 730시간.

| 구성 요소 | 사양 | 월 비용 |
| --- | --- | --- |
| EC2 | t4g.small · 2 vCPU · 2GiB | $15.2 |
| EBS | gp3 20GB | $1.8 |
| 공인 IPv4 | 1개 | $3.6 |
| DB (Supabase) | 무료 플랜 · Nano · PostgreSQL 17 | $0 |
| 기타 | Route 53 · ECR · S3 | 약 $0.9 |
| CloudFront · Grafana Cloud | 무료 범위 | $0 |
| **합계** | | **약 $22** |

노드 메모리는 2GiB + 스왑 2GiB다. 컨테이너 한도 합은 약 1.27GiB(앱 768Mi · Alloy 256Mi · Redis 64Mi × 2 · Traefik 96Mi · node-exporter 48Mi). 실측값은 아래와 같다.

| 2026-12-04 전환 직후 실측 (부하 없음) | 배포 직후 | 약 17분 뒤 |
| --- | --- | --- |
| 노드 available | 765Mi | 694Mi |
| 스왑 사용 | 49Mi | 47Mi |
| app | 434Mi | 465Mi |
| alloy | 237Mi | 200Mi |
| traefik · redis · redis-cache · node-exporter 합 | 약 49Mi | 약 50Mi |

OOM은 없었다. Alloy는 시작 직후 한도(256Mi)에 가까웠다. 부하를 건 측정은 compose에서 아직 하지 않았다.

**앱 컨테이너 한도(768Mi)는 올리지 않는다.** 올리면 부하 때 노드 여유가 사라져 "앱 재시작"이 "노드 위험"이 된다. 대신 한도 안에서 힙 비율 · 스레드 수를 조정하고(`envs/dev/app.yaml` javaOpts), 넘치는 요청은 앱이 거절한다(server 레포).

## 보안 원칙

- 장기 액세스 키가 없다. 사람은 SSO, GitHub Actions는 OIDC, 노드는 인스턴스 역할
- 노드에 SSH를 열지 않는다. 접속은 SSM Session Manager로만
- 노드는 CloudFront를 거친 요청만 받는다. DB(Supabase)는 dev 노드 IP에서 오는 접속만 받고, 사람은 SSM 포트 포워딩으로 노드를 거쳐 들어간다
- 비밀 값은 Parameter Store에만 두고, Git에는 이름만 둔다
- 이미지 태그는 커밋 SHA로 고정하고 덮어쓸 수 없다
- 사진은 클라이언트가 서명 URL로 S3에 바로 올린다. 앱 권한에 객체 삭제가 없다
