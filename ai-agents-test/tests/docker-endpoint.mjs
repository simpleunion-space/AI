import { createDockerClient } from "../scripts/docker.mjs";

try {
  const docker = createDockerClient({ cwd: process.cwd(), env: process.env });
  console.log(await docker.verifyLocalEngine());
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
