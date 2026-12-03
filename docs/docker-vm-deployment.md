# Docker VM Deployment

This guide deploys the image uploader to a Linux VM running on Proxmox. The app runs in Docker, persists SQLite data in a Docker volume, and is exposed on your local network through Caddy at `http://<VM_LAN_IP>`.

## Architecture

- Build the Docker image on your Mac.
- Push the image to a private registry reachable by the VM.
- Run the app and Caddy with Docker Compose on the VM.
- Keep the Next.js app private on the Compose network; expose only Caddy on port 80.
- Store the SQLite database at `/app/data/image-uploader.db` in the `image-uploader-data` Docker volume.

If the VM has a git clone of this repository, it can build each update itself instead of pulling from a registry: run `git pull`, then `./deploy/redeploy.sh`. See [Update from git with the redeploy script](#update-from-git-with-the-redeploy-script).

## Prerequisites

On your Mac:

- Docker Desktop or another Docker engine with Buildx.
- Login access to your private registry.

On the VM:

- A Linux user with SSH access.
- Docker Engine and the Docker Compose plugin installed.
- Login access to the same private registry.
- LAN firewall rules allowing inbound TCP port 80.

## Build and Push from the Mac

Choose a version tag and registry path:

```bash
export IMAGE_TAG=registry.example.com/image-uploader:2026-05-06
docker login registry.example.com
docker buildx build --platform linux/amd64 -t "$IMAGE_TAG" --push .
```

Use `--platform linux/amd64` for a typical Proxmox VM. Change it only if your VM uses a different CPU architecture.

## Configure the VM

Copy or clone this repository to the VM so it has `deploy/docker-compose.yml` and `deploy/Caddyfile`.

Create a VM-only `.env` file in the repository root:

```bash
IMAGE_UPLOADER_IMAGE=registry.example.com/image-uploader:2026-05-06
AWS_ACCESS_KEY_ID=replace-me
AWS_SECRET_ACCESS_KEY=replace-me
AWS_REGION=us-east-1
S3_BUCKET=your-images-bucket
S3_PREFIX=
PUBLIC_BASE_URL=https://cdn.example.com
SNIPPET_COMPONENT=BlogImage
S3_VISIBILITY=policy
```

Do not commit this file. It contains deployment secrets.

## Start the App

From the repository root on the VM:

```bash
docker login registry.example.com
docker compose --env-file .env -f deploy/docker-compose.yml pull
docker compose --env-file .env -f deploy/docker-compose.yml up -d
docker compose --env-file .env -f deploy/docker-compose.yml ps
```

Open the app from another device on the same network:

```text
http://<VM_LAN_IP>
```

The app container is not published directly. Caddy receives LAN traffic on port 80 and proxies it to `app:3000`.

## Verify the Deployment

Run these checks on the VM:

```bash
curl http://localhost
docker compose --env-file .env -f deploy/docker-compose.yml logs --tail=100 app
```

Then upload a test image through the browser and confirm:

- The image appears in your S3 bucket.
- The generated snippet uses the configured `SNIPPET_COMPONENT`.
- Data remains after `docker compose --env-file .env -f deploy/docker-compose.yml restart app`.

## Update and Roll Back

To update, build and push a new image tag from the Mac, then edit `IMAGE_UPLOADER_IMAGE` in the VM `.env` file and run:

```bash
docker compose --env-file .env -f deploy/docker-compose.yml pull app
docker compose --env-file .env -f deploy/docker-compose.yml up -d app
```

To roll back, set `IMAGE_UPLOADER_IMAGE` back to the previous working tag and run the same two commands.

## Update from git with the redeploy script

With a git clone on the VM, the VM can build and deploy each update itself:

```bash
git pull
./deploy/redeploy.sh
```

### One-time setup

1. Clone the repository with credentials that work without a prompt: an SSH deploy key (read-only is enough), or HTTPS with a saved token (for example `gh auth login` followed by `gh auth setup-git`). The script checks this on every run and explains how to fix it if it fails.
2. Add your user to the `docker` group, then log out and back in: `sudo usermod -aG docker $USER`. Don't run the script with `sudo`, because git would then use root's credentials instead of yours.
3. Create `.env` as described in [Configure the VM](#configure-the-vm), but set `IMAGE_UPLOADER_IMAGE=image-uploader:latest`. The script always deploys the image it just built, and this setting makes manual `docker compose` commands use the same image. Then run `chmod 600 .env`.
4. Install `curl` (`sudo apt install curl`) so the script can check the site through Caddy.

### What the script does

1. Checks for git, Docker, the Compose and Buildx plugins, Docker access, and free disk space.
2. Checks that git can fetch from the remote with all password prompts turned off, then checks for an unfinished merge, a checkout that is behind its upstream, and uncommitted changes.
3. Checks `.env`: required values are present, placeholders were replaced, `PUBLIC_BASE_URL` is a full URL, and `S3_VISIBILITY` is valid. It also checks that the file isn't readable by other users and that Compose accepts the configuration. It finds the running deployment and stops if it sees app data that belongs to a different Compose project, so a renamed folder can't silently start the app with an empty database.
4. Builds `image-uploader:<commit>` while the current version keeps serving, and pulls a newer Caddy image if one exists. A failed build changes nothing.
5. Stops the app and backs up the SQLite volume.
6. Starts the new version. If `deploy/Caddyfile` changed, it also restarts Caddy.
7. Opens `/` and `/assets` inside the app container. Opening `/assets` makes the app create any missing SQLite tables, so this applies database changes and checks that they worked. It then checks the site through Caddy. If the app doesn't come up, the script rolls back to the previous image on its own.
8. Tags the new image as `image-uploader:latest`, keeps the three newest app images, and removes build leftovers.

Every error says what went wrong and what to try, and ends with the path to the full log.

Options (`./deploy/redeploy.sh --help` lists them all):

- `--skip-backup`: skip the database backup.
- `--no-cache`: rebuild from scratch, ignoring Docker's build cache.
- `--no-pull`: don't check Docker Hub for newer Node and Caddy images, for when the VM is offline.

### Logs, backups, and images

- Logs: `deploy/logs/redeploy-<date>-<time>.log`. The last 30 are kept. The log includes the full build output, and the app's output from any version that failed.
- Database backups: `~/image-uploader-backups/image-uploader-data-<date>-<time>.tgz`. The last 10 are kept. Set `BACKUP_DIR` or `BACKUPS_TO_KEEP` to change this.
- Images: `image-uploader:<commit>` for each deploy, `image-uploader:latest` for the version that is running, and `image-uploader:rollback` for the version before it.

### Roll back by hand

To go back to the version that was running before the last deploy:

```bash
IMAGE_UPLOADER_IMAGE=image-uploader:rollback docker compose --env-file .env -f deploy/docker-compose.yml up -d app
```

To go back further, list the kept images with `docker images image-uploader` and use one of the commit tags instead.

### Restore a database backup

Find the data volume's name with `docker volume ls --filter name=image-uploader-data` (usually `deploy_image-uploader-data`), then run:

```bash
docker compose --env-file .env -f deploy/docker-compose.yml stop app
docker run --rm --user 0:0 --entrypoint sh \
  -v deploy_image-uploader-data:/data -v ~/image-uploader-backups:/backup image-uploader:latest \
  -c 'find /data -mindepth 1 -delete && tar xzf /backup/image-uploader-data-YYYYMMDD-HHMMSS.tgz -C /data'
docker compose --env-file .env -f deploy/docker-compose.yml start app
```

## Back Up SQLite Data

`redeploy.sh` backs up the database on every deploy. To take a backup by hand, stop the app first so the SQLite WAL files are consistent. Compose names the volume after the project, which is `deploy` (the folder holding the compose file) unless `COMPOSE_PROJECT_NAME` is set; `docker volume ls --filter name=image-uploader-data` shows the exact name.

```bash
docker compose --env-file .env -f deploy/docker-compose.yml stop app
docker run --rm -v deploy_image-uploader-data:/data -v "$PWD:/backup" alpine \
  sh -c 'tar czf /backup/image-uploader-data-backup.tgz -C /data .'
docker compose --env-file .env -f deploy/docker-compose.yml start app
```

Keep the backup outside the repository if it contains real catalog data.

## Troubleshooting

- `Missing S3_BUCKET`: add `S3_BUCKET` to the VM `.env`.
- Upload succeeds but public URLs fail: verify `PUBLIC_BASE_URL`, bucket policy, and `S3_VISIBILITY`.
- `permission denied` on port 80: confirm no other service is using port 80 and the VM firewall allows LAN access.
- Native dependency failures during build: rebuild for the VM architecture and avoid copying `node_modules` from the Mac.
- `redeploy.sh` stopped with an error: the message says what failed, whether the old version is still running, and what to try. The full log is at the path it prints, under `deploy/logs/`.
