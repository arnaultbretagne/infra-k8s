# Run by the tests workflow from this folder (tests/README.md): Docker pulls the real images, then the test.
set -euo pipefail
npm ci --no-audit --no-fund
docker version --format 'docker {{.Server.Version}}'
npm test
