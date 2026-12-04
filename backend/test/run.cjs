const {spawnSync}=require('node:child_process');
for(const file of [
  'services/nav-proxy/test/navigation_routes.test.cjs',
  'services/nav-proxy/test/nav_discovery.test.cjs',
  'services/scene-vlm/test/scene_description.test.cjs',
  'services/scene-vlm/test/scene_mode.test.cjs',
  'services/scene-vlm/test/scene_provider_probe.test.cjs',
  'services/scene-vlm/test/scene_trial.test.cjs',
  'services/user-data/test/photo_policy.test.cjs',
  'services/user-data/test/feedback_intake.test.cjs',
  'test/firestore.test.cjs',
  'test/photo_functions.test.cjs',
]) {
  const result=spawnSync(process.execPath,['--test',file],{stdio:'inherit',env:process.env});
  if(result.status!==0) process.exit(result.status||1);
}
