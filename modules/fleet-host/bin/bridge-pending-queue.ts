import { executeRemoteComputeTool } from '../src/remote-compute.ts';

const [action, arg1, arg2] = process.argv.slice(2);
const stateDir = action === 'cancel' ? arg2 : arg1;
if (stateDir) {
  process.env.OPL_BRIDGE_STATE_DIR = stateDir;
}

try {
  if (action === 'drain') {
    await executeRemoteComputeTool('remote_queue', { action: 'drain' });
  } else if (action === 'cancel') {
    await executeRemoteComputeTool('remote_queue', {
      action: 'cancel',
      queue_id: arg1,
    });
  } else {
    throw new Error('用法: bridge-pending-queue.ts <drain|cancel> [queue_id] [state_dir]');
  }
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
}
