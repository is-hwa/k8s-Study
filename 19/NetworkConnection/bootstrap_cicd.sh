#!/usr/bin/env bash
set -euo pipefail

# ==== 설정값(필요시 수정) ====
GH_USER="is-hwa"
DOCKERHUB_ID="is-hwa0308"   # ← 본인 Docker Hub ID로 변경 가능
APP_REPO="cicd-app"
MF_REPO="cicd-manifests"
DEFAULT_BRANCH="main"
NODEPORT="30080"
K8S_NS_APP="app-dev"
K8S_NS_ARGO="argocd"

# gh( GitHub CLI ) 존재 여부
have_gh() { command -v gh >/dev/null 2>&1; }

echo "==> 작업 디렉터리: $(pwd)"

# -----------------------------------------------------------------------------
# 1) manifests 리포 생성
# -----------------------------------------------------------------------------
echo "==> ${MF_REPO} 스캐폴드 생성"
rm -rf "${MF_REPO}" && mkdir -p "${MF_REPO}"/{base,overlays/dev,argocd}

# base/deployment.yaml
cat > "${MF_REPO}/base/deployment.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cicd-app
spec:
  replicas: 2
  selector:
    matchLabels:
      app: cicd-app
  template:
    metadata:
      labels:
        app: cicd-app
    spec:
      containers:
      - name: app
        image: docker.io/${DOCKERHUB_ID}/cicd-app:latest
        ports:
        - containerPort: 8000
        readinessProbe:
          httpGet:
            path: /healthz
            port: 8000
          initialDelaySeconds: 5
          periodSeconds: 5
        livenessProbe:
          httpGet:
            path: /healthz
            port: 8000
          initialDelaySeconds: 10
          periodSeconds: 10
EOF

# base/service.yaml
cat > "${MF_REPO}/base/service.yaml" <<EOF
apiVersion: v1
kind: Service
metadata:
  name: cicd-app
spec:
  type: NodePort
  selector:
    app: cicd-app
  ports:
    - port: 8000
      targetPort: 8000
      nodePort: ${NODEPORT}
EOF

# base/kustomization.yaml
cat > "${MF_REPO}/base/kustomization.yaml" <<EOF
resources:
  - deployment.yaml
  - service.yaml
images:
  - name: docker.io/${DOCKERHUB_ID}/cicd-app
    newTag: latest
EOF

# overlays/dev/kustomization.yaml
cat > "${MF_REPO}/overlays/dev/kustomization.yaml" <<'EOF'
resources:
  - ../../base
namePrefix: dev-
commonLabels:
  env: dev
images:
  - name: docker.io/REPLACE_DOCKERHUB_ID/cicd-app
    newTag: latest
EOF
# DOCKERHUB_ID 치환
sed -i "s#REPLACE_DOCKERHUB_ID#${DOCKERHUB_ID}#g" "${MF_REPO}/overlays/dev/kustomization.yaml"

# argocd/app-cicd-dev.yaml
cat > "${MF_REPO}/argocd/app-cicd-dev.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: cicd-app-dev
  namespace: ${K8S_NS_ARGO}
spec:
  project: default
  source:
    repoURL: https://github.com/${GH_USER}/${MF_REPO}.git
    targetRevision: ${DEFAULT_BRANCH}
    path: overlays/dev
  destination:
    server: https://kubernetes.default.svc
    namespace: ${K8S_NS_APP}
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
EOF

(
  cd "${MF_REPO}"
  git init -b "${DEFAULT_BRANCH}"
  git add .
  git commit -m "init: manifests(base+dev overlay+argo app)"
  if have_gh; then
    gh repo create "${GH_USER}/${MF_REPO}" --public --source=. --remote=origin --push
  else
    echo "=> 수동 푸시 필요:  cd ${MF_REPO} && git remote add origin https://github.com/${GH_USER}/${MF_REPO}.git && git push -u origin ${DEFAULT_BRANCH}"
  fi
)

# -----------------------------------------------------------------------------
# 2) app 리포 생성
# -----------------------------------------------------------------------------
echo "==> ${APP_REPO} 스캐폴드 생성"
rm -rf "${APP_REPO}" && mkdir -p "${APP_REPO}"/{app,tests,.github/workflows}

# app/main.py
cat > "${APP_REPO}/app/main.py" <<'EOF'
from fastapi import FastAPI
app = FastAPI()

@app.get("/healthz")
def healthz():
    return {"status": "ok"}

@app.get("/")
def root():
    return {"message": "CI/CD demo"}
EOF

# tests/test_health.py
cat > "${APP_REPO}/tests/test_health.py" <<'EOF'
from fastapi.testclient import TestClient
from app.main import app

def test_health():
    c = TestClient(app)
    r = c.get("/healthz")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"
EOF

# requirements.txt (TestClient 의존성 보장 위해 httpx 포함)
cat > "${APP_REPO}/requirements.txt" <<'EOF'
fastapi
uvicorn[standard]
httpx
EOF

# .dockerignore
cat > "${APP_REPO}/.dockerignore" <<'EOF'
__pycache__
*.pyc
.git
EOF

# Dockerfile
cat > "${APP_REPO}/Dockerfile" <<'EOF'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app app
ENV PORT=8000
EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
EOF

# .github/workflows/ci.yml
cat > "${APP_REPO}/.github/workflows/ci.yml" <<'EOF'
name: CI-Build-Push-And-Bump
on:
  push:
    branches: [ "main" ]
  pull_request:

jobs:
  build_test_push_bump:
    runs-on: ubuntu-latest
    permissions:
      contents: write
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-python@v5
        with:
          python-version: '3.11'

      - name: Install deps & test
        run: |
          pip install -r requirements.txt pytest
          pytest -q

      - name: Set up Buildx
        uses: docker/setup-buildx-action@v3

      - name: Login to DockerHub
        uses: docker/login-action@v3
        with:
          username: ${{ secrets.DOCKERHUB_USERNAME }}
          password: ${{ secrets.DOCKERHUB_TOKEN }}

      - name: Build & Push
        uses: docker/build-push-action@v6
        with:
          push: true
          tags: |
            docker.io/${{ secrets.DOCKERHUB_USERNAME }}/cicd-app:${{ github.sha }}
            docker.io/${{ secrets.DOCKERHUB_USERNAME }}/cicd-app:latest

      - name: Bump manifests (dev overlay) to new image SHA
        env:
          MANIFESTS_PAT: ${{ secrets.MANIFESTS_PAT }}
          MANIFESTS_REPO: ${{ secrets.MANIFESTS_REPO }}
          SHA: ${{ github.sha }}
        run: |
          git clone https://x-access-token:${MANIFESTS_PAT}@github.com/${MANIFESTS_REPO}.git manifests
          cd manifests/overlays/dev
          sed -i.bak "s#^\(\s*newTag:\s*\).*#\1${SHA}#g" kustomization.yaml
          git config user.name "github-actions"
          git config user.email "actions@github.com"
          git commit -am "dev: bump image to ${SHA}"
          git push
EOF

(
  cd "${APP_REPO}"
  git init -b "${DEFAULT_BRANCH}"
  git add .
  git commit -m "init: app(fastapi+tests+dockerfile+ci)"
  if have_gh; then
    gh repo create "${GH_USER}/${APP_REPO}" --public --source=. --remote=origin --push
  else
    echo "=> 수동 푸시 필요:  cd ${APP_REPO} && git remote add origin https://github.com/${GH_USER}/${APP_REPO}.git && git push -u origin ${DEFAULT_BRANCH}"
  fi
)

# -----------------------------------------------------------------------------
# 3) GitHub Secrets 설정(gh CLI 있을 때만)
# -----------------------------------------------------------------------------
if have_gh; then
  echo "==> GitHub Secrets 설정 시도(${APP_REPO})"
  gh secret set DOCKERHUB_USERNAME -R "${GH_USER}/${APP_REPO}" -b"${DOCKERHUB_ID}" || true
  echo "    - DOCKERHUB_TOKEN, MANIFESTS_PAT 은 보안상 직접 입력하라."
  echo "      예시:"
  echo "      gh secret set DOCKERHUB_TOKEN -R ${GH_USER}/${APP_REPO}    # Docker Hub 액세스 토큰 붙여넣기"
  echo "      gh secret set MANIFESTS_PAT  -R ${GH_USER}/${APP_REPO}    # cicd-manifests write 권한 PAT 붙여넣기"
  gh secret set MANIFESTS_REPO -R "${GH_USER}/${APP_REPO}" -b"${GH_USER}/${MF_REPO}" || true
fi

# -----------------------------------------------------------------------------
# 4) 클러스터(선택) 기본 준비 안내
# -----------------------------------------------------------------------------
cat <<MSG

[다음 단계 안내]

(1) GitHub 리포가 생성/푸시되지 않았다면 위 출력의 '수동 푸시' 명령으로 두 리포를 원격에 올려라.

(2) GitHub Secrets(리포: ${APP_REPO}) 등록
    - DOCKERHUB_USERNAME = ${DOCKERHUB_ID}
    - DOCKERHUB_TOKEN    = <Docker Hub Access Token>
    - MANIFESTS_PAT      = <GitHub Fine-grained PAT (repo: ${MF_REPO} 콘텐츠 write 권한)>
    - MANIFESTS_REPO     = ${GH_USER}/${MF_REPO}

    gh CLI가 있다면:
      gh secret set DOCKERHUB_TOKEN -R ${GH_USER}/${APP_REPO}
      gh secret set MANIFESTS_PAT  -R ${GH_USER}/${APP_REPO}

(3) 클러스터에 Argo CD 설치 및 네임스페이스 생성(CentOS9, kubectl 사용)
      kubectl create ns ${K8S_NS_APP} || true
      kubectl create ns ${K8S_NS_ARGO} || true
      kubectl -n ${K8S_NS_ARGO} apply -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
      kubectl -n ${K8S_NS_ARGO} rollout status deploy/argocd-server

    Argo CD Application 등록:
      # 로컬에 ${MF_REPO}가 있는 위치에서
      kubectl apply -f ${MF_REPO}/argocd/app-cicd-dev.yaml
      ku

