# GitOps deployment procedure (app-gitops)

## Preconditions
Same as the manual procedure (`capstone-manual/PROCEDURE.md`): no Docker containers, uptime of at least 5 minutes, node IP matches the Wi-Fi address, `free -m` recorded before each series.
- `capstone-app` working tree is clean (`git status`)
- Application `capstone-app` in Argo CD is `Synced` and `Healthy`

## Deploy
1. **Tag the release** (the only manual step)
   ```bash
   cd ~/capstone/capstone-app
   git tag v<VERSION>
   git push origin v<VERSION>
   ```
2. **Automated**: GitHub Actions runs the tests, builds and pushes the image to GHCR and commits `newTag: <VERSION>` to this repository.
3. **Automated**: Argo CD detects the new commit (polling every 30 s) and syncs `app-gitops`.

No hard refresh is used, so the measured times include the normal detection delay.

### Definition of done (deploy)
`kubectl rollout status` succeeds **and** the Service returns the new version.

## Rollback
1. **Revert the deploy commit**
   ```bash
   cd ~/capstone/capstone-gitops
   git pull                      # CI commits here, get its latest commit first
   git log --oneline -5          # find the "Deploy v<VERSION>" commit
   git revert --no-edit <SHA>
   git push
   ```
2. **Automated**: Argo CD syncs the previous `newTag`.

The cluster is never changed by hand, so there is no drift to fix. The revert stays in the Git history with author and time.
Do not use the Rollback button in the Argo CD UI: it changes the cluster without changing Git and turns off automated sync.

### Definition of done (rollback)
The Service returns `<PREVIOUS>` **and** the application is `Synced` and `Healthy` at the revert commit.
