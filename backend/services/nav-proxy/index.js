'use strict';

const {onCall, HttpsError} = require('firebase-functions/v2/https');
const {defineSecret} = require('firebase-functions/params');
const navigationRoutes = require('./navigation_routes');

const routesKey = defineSecret('GOOGLE_ROUTES_API_KEY');
const options = {
  region: 'asia-east2',
  enforceAppCheck: true,
  maxInstances: 4,
  concurrency: 20,
  memory: '256MiB',
  timeoutSeconds: 20,
  secrets: [routesKey],
};

// 訪客步行路線代理：只驗證 App Check 與座標格式，不載入 sharp 或 Firebase Admin，維持最低冷啟動延遲。
exports.computeWalkingRoute = onCall(options, async request => {
  try {
    navigationRoutes.requireAppCheck(request);
    return await navigationRoutes.computeWalkingRoute(request.data, {key: routesKey.value()});
  } catch (e) {
    throw new HttpsError(
      e instanceof navigationRoutes.RouteFailure ? e.code : 'unavailable',
      e instanceof navigationRoutes.RouteFailure ? e.message : '路線服務暫時不可用。',
    );
  }
});
