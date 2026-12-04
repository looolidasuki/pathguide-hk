'use strict';

const {HttpsError} = require('firebase-functions/v2/https');

/**
 * 驗證 Google 登入身分、expectedUid 與（可選）5 分鐘內近期重新驗證。
 * 錯誤訊息維持固定分類碼，由 mapUserDataError 轉為對應的 HttpsError。
 */
function requireGoogle(request, recent = false) {
  const auth = request?.auth;
  if (!auth || auth.token?.firebase?.sign_in_provider !== 'google.com') {
    throw new Error('unauthenticated');
  }
  if (request.data?.expectedUid !== auth.uid) {
    throw new Error('permission-denied');
  }
  if (
    recent &&
    (!Number.isInteger(auth.token.auth_time) ||
      Date.now() / 1000 - auth.token.auth_time >= 300 ||
      auth.token.auth_time > Date.now() / 1000)
  ) {
    throw new Error('recent-login-required');
  }
  return auth.uid;
}

/**
 * 在交易內檢查帳號有效且未被標記刪除（account_deletions guard）。
 * 若 requireConsent 為 true，同時驗證相片同意版本與 epoch。
 */
async function readAccountState(
  tx,
  db,
  uid,
  {requireConsent = false, epoch = null, noticeVersion = null} = {},
) {
  const userRef = db.doc(`users/${uid}`);
  const guardRef = db.doc(`account_deletions/${uid}`);
  const consentRef = db.doc(`users/${uid}/private/photoConsent`);
  const [userSnap, guardSnap, consentSnap] = await Promise.all([
    tx.get(userRef),
    tx.get(guardRef),
    tx.get(consentRef),
  ]);
  if (guardSnap.exists || userSnap.data()?.status !== 'active') {
    throw new Error('account-unavailable');
  }
  const consentData = consentSnap.data();
  if (
    requireConsent &&
    (!consentData?.enabled ||
      consentData?.noticeVersion !== noticeVersion ||
      consentData?.epoch !== epoch)
  ) {
    throw new Error('consent-required');
  }
  return consentData;
}

function mapUserDataError(error, fallbackMessage) {
  if (error instanceof HttpsError) return error;
  const msg = error?.message;
  const code = ['unauthenticated', 'permission-denied', 'invalid-argument', 'resource-exhausted'].includes(msg)
    ? msg
    : msg === 'recent-login-required'
    ? 'failed-precondition'
    : msg?.startsWith('invalid-')
    ? 'invalid-argument'
    : 'failed-precondition';
  return new HttpsError(code, fallbackMessage);
}

module.exports = {
  requireGoogle,
  readAccountState,
  mapUserDataError,
};
