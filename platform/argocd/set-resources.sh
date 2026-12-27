#!/usr/bin/env bash
# Requests for the running Argo CD components (no limits yet).
# Based on 7-day peaks from Prometheus (27 Dec 2026), idle load, about x1.5 headroom.
set -euo pipefail
kubectl set resources statefulset argocd-application-controller -n argocd --requests=cpu=50m,memory=128Mi
kubectl set resources deployment  argocd-repo-server            -n argocd --requests=cpu=25m,memory=96Mi
kubectl set resources deployment  argocd-server                 -n argocd --requests=cpu=10m,memory=64Mi
kubectl set resources deployment  argocd-redis                  -n argocd --requests=cpu=20m,memory=32Mi
