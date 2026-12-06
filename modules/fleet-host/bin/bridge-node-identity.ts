import { updateFleetNodeIdentity } from "../src/remote-compute.ts";

const [node_id, new_node_id, display_name, stateDir] = process.argv.slice(2);
try {
  await updateFleetNodeIdentity({ node_id, new_node_id, display_name }, stateDir);
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
}
