'use strict';

const {onCall} = require('firebase-functions/v2/https');
const {onSchedule} = require('firebase-functions/v2/scheduler');
const {onObjectFinalized} = require('firebase-functions/v2/storage');
const {FieldValue, Timestamp} = require('firebase-admin/firestore');
const {createHash} = require('node:crypto');
const sharp = require('sharp');
const policy = require('./photo_policy');
const {requireGoogle, readAccountState, mapUserDataError} = require('./auth_guard');

const PHOTO_FAIL_MSG = '照片請求未完成；請核對同意、帳號狀態、配額及影像後重試。';

function createPhotoFunctions({db, storage, options}) {
  const user = uid => db.doc(`users/${uid}`);
  const consent = uid => db.doc(`users/${uid}/private/photoConsent`);
  const guard = uid => db.doc(`account_deletions/${uid}`);
  const photoRef = (uid, id) => db.doc(`users/${uid}/photos/${id}`);
  const storagePath = (uid, id) => `unconfirmed_photos/${uid}/${id}.jpg`;

  const state = (tx, uid, requireConsent = false, epoch = null) =>
    readAccountState(tx, db, uid, {
      requireConsent,
      epoch,
      noticeVersion: policy.NOTICE,
    });

  const getPhotoConsent = onCall(options, async request => {
    try {
      const uid = requireGoogle(request);
      const current = await db.runTransaction(tx => state(tx, uid));
      return {
        enabled: current?.enabled === true && current.noticeVersion === policy.NOTICE,
        epoch: current?.epoch || 0,
      };
    } catch (e) {
      throw mapUserDataError(e, PHOTO_FAIL_MSG);
    }
  });

  const setPhotoConsent = onCall(options, async request => {
    try {
      const uid = requireGoogle(request);
      if (typeof request.data?.enabled !== 'boolean' || request.data.noticeVersion !== policy.NOTICE) {
        throw new Error('invalid-argument');
      }
      return await db.runTransaction(async tx => {
        const old = await state(tx, uid);
        const epoch = (old?.epoch || 0) + 1;
        tx.set(consent(uid), {
          schemaVersion: 1,
          ownerUid: uid,
          purpose: 'personal_model_photos',
          noticeVersion: policy.NOTICE,
          enabled: request.data.enabled,
          epoch,
          updatedAt: FieldValue.serverTimestamp(),
          ...(request.data.enabled
            ? {consentedAt: FieldValue.serverTimestamp()}
            : {revokedAt: FieldValue.serverTimestamp()}),
        });
        return {enabled: request.data.enabled, epoch};
      });
    } catch (e) {
      throw mapUserDataError(e, PHOTO_FAIL_MSG);
    }
  });

  const submitPhoto = onCall(options, async request => {
    try {
      const uid = requireGoogle(request);
      const id = request.data?.photoId;
      const {jpeg, metadata} = policy.validateCandidate(request.data);
      // Decode with pixel limits and re-encode: no EXIF, GPS, XMP or UI overlays are added.
      const image = sharp(jpeg, {limitInputPixels: 4000000, failOn: 'warning'});
      const info = await image.metadata();
      if (
        info.format !== 'jpeg' ||
        info.width !== metadata.width ||
        info.height !== metadata.height ||
        (info.orientation && info.orientation !== 1)
      ) {
        throw new Error('invalid-image');
      }
      const clean = await image.jpeg({quality: 85}).toBuffer();
      if (clean.length > policy.MAX_BYTES) throw new Error('invalid-image');
      const sourceSha256 = metadata.sha256;
      const sha256 = createHash('sha256').update(clean).digest('hex');
      const ref = photoRef(uid, id);
      const epoch = request.data.consentEpoch;

      const existing = await db.runTransaction(async tx => {
        await state(tx, uid, true, epoch);
        const old = await tx.get(ref);
        if (old.exists) {
          if (
            old.data().sourceSha256 !== sourceSha256 ||
            old.data().consentEpoch !== epoch ||
            old.data().uploadStatus === 'expired'
          ) {
            throw new Error('candidate-conflict');
          }
          return old.data();
        }
        const day = new Date().toISOString().slice(0, 10);
        const quotaRef = db.doc(`users/${uid}/photoQuotas/${day}`);
        const counts = await tx.get(quotaRef);
        const values = counts.data() || {};
        const next = policy.quota(values, metadata.trigger);
        const now = Date.now();
        if (
          metadata.trigger !== 'manual_report' &&
          values.lastAutoAt &&
          now - values.lastAutoAt.toMillis() < 30000
        ) {
          throw new Error('resource-exhausted');
        }
        if (
          metadata.trigger === 'scene_sample' &&
          values.lastSceneAt &&
          now - values.lastSceneAt.toMillis() < 60000
        ) {
          throw new Error('resource-exhausted');
        }
        tx.set(quotaRef, {
          ...values,
          ...next,
          updatedAt: FieldValue.serverTimestamp(),
          ...(metadata.trigger !== 'manual_report' ? {lastAutoAt: FieldValue.serverTimestamp()} : {}),
          ...(metadata.trigger === 'scene_sample' ? {lastSceneAt: FieldValue.serverTimestamp()} : {}),
        });
        tx.create(ref, {
          schemaVersion: 1,
          ownerUid: uid,
          photoId: id,
          clientCandidateId: id,
          consentEpoch: epoch,
          ...metadata,
          sourceSha256,
          sha256,
          storagePath: storagePath(uid, id),
          uploadStatus: 'allocated',
          reviewStatus: 'unavailable',
          createdAt: FieldValue.serverTimestamp(),
          updatedAt: FieldValue.serverTimestamp(),
          expiresAt: Timestamp.fromMillis(Date.now() + 30 * 86400000),
        });
        return null;
      });

      if (existing?.uploadStatus === 'validated') {
        return {photoId: id, uploadStatus: 'validated'};
      }
      const file = storage.bucket().file(storagePath(uid, id));
      try {
        await file.save(clean, {
          resumable: false,
          contentType: 'image/jpeg',
          preconditionOpts: {ifGenerationMatch: 0},
          metadata: {
            metadata: {
              ownerUid: uid,
              photoId: id,
              sourceSha256,
              sha256,
              consentEpoch: String(epoch),
            },
          },
        });
      } catch (e) {
        if (Number(e.code) !== 412) throw e;
        const [meta] = await file.getMetadata();
        if (
          meta.metadata?.sourceSha256 !== sourceSha256 ||
          meta.metadata?.consentEpoch !== String(epoch)
        ) {
          throw new Error('candidate-conflict');
        }
      }
      const [object] = await file.getMetadata();
      try {
        await db.runTransaction(async tx => {
          await state(tx, uid, true, epoch);
          const old = await tx.get(ref);
          if (
            !old.exists ||
            old.data().sourceSha256 !== sourceSha256 ||
            old.data().consentEpoch !== epoch
          ) {
            throw new Error('candidate-conflict');
          }
          tx.update(ref, {
            uploadStatus: 'validated',
            reviewStatus: 'pending',
            objectGeneration: object.generation,
            sha256: object.metadata.sha256,
            bytes: Number(object.size),
            updatedAt: FieldValue.serverTimestamp(),
          });
        });
      } catch (e) {
        await file.delete({ifGenerationMatch: object.generation, ignoreNotFound: true});
        throw e;
      }
      return {photoId: id, uploadStatus: 'validated'};
    } catch (e) {
      throw mapUserDataError(e, PHOTO_FAIL_MSG);
    }
  });

  // 需近期重新驗證；寫入刪除墓碑後清理此 UID 下的所有相片、回饋附件與子集合。
  const deletePhotoAccountData = onCall({...options, timeoutSeconds: 300}, async request => {
    try {
      const uid = requireGoogle(request, true);
      await db.runTransaction(async tx => {
        const g = await tx.get(guard(uid));
        if (!g.exists) {
          tx.create(guard(uid), {schemaVersion: 1, createdAt: FieldValue.serverTimestamp()});
        }
        tx.set(user(uid), {status: 'deleting'}, {merge: true});
      });
      await Promise.all([
        storage.bucket().deleteFiles({prefix: `unconfirmed_photos/${uid}/`, force: false}),
        storage.bucket().deleteFiles({prefix: `feedback_attachments/${uid}/`, force: false}),
      ]);
      await db.recursiveDelete(user(uid));
      return {status: 'data_deleted'};
    } catch (e) {
      throw mapUserDataError(e, PHOTO_FAIL_MSG);
    }
  });

  const expirePhotoCandidates = onSchedule(
    {region: 'asia-east2', schedule: 'every 60 minutes', maxInstances: 1},
    async () => {
      const expired = await db
        .collectionGroup('photos')
        .where('expiresAt', '<=', Timestamp.now())
        .limit(200)
        .get();
      for (const doc of expired.docs) {
        const p = doc.data();
        if (!['pending', 'unavailable', 'rejected'].includes(p.reviewStatus) || !p.ownerUid || !p.photoId) {
          continue;
        }
        const file = storage.bucket().file(storagePath(p.ownerUid, p.photoId));
        await file.delete({ignoreNotFound: true});
        await doc.ref.delete();
      }
    },
  );

  const removeLatePhotoObjects = onObjectFinalized({region: 'asia-east2', maxInstances: 2}, async event => {
    const object = event.data;
    const match = /^unconfirmed_photos\/([^/]+)\/([a-f0-9]{32})\.jpg$/.exec(object.name || '');
    if (!match) return;
    const [, uid, id] = match;
    const [u, g, c, p] = await Promise.all([
      user(uid).get(),
      guard(uid).get(),
      consent(uid).get(),
      photoRef(uid, id).get(),
    ]);
    const valid =
      u.data()?.status === 'active' &&
      !g.exists &&
      c.data()?.enabled &&
      c.data()?.noticeVersion === policy.NOTICE &&
      String(c.data()?.epoch) === object.metadata?.consentEpoch &&
      p.data()?.sourceSha256 === object.metadata?.sourceSha256;
    if (!valid) {
      await storage.bucket(object.bucket).file(object.name).delete({
        ifGenerationMatch: object.generation,
        ignoreNotFound: true,
      });
    }
  });

  const listPhotoProgress = onCall(options, async request => {
    try {
      const uid = requireGoogle(request);
      await db.runTransaction(tx => state(tx, uid));
      const docs = await db.collection(`users/${uid}/photos`).orderBy('createdAt', 'desc').limit(20).get();
      return {
        photos: docs.docs.map(doc => ({
          photoId: doc.id,
          uploadStatus: doc.data().uploadStatus,
          reviewStatus: doc.data().reviewStatus,
        })),
      };
    } catch (e) {
      throw mapUserDataError(e, PHOTO_FAIL_MSG);
    }
  });

  return {
    getPhotoConsent,
    setPhotoConsent,
    submitPhoto,
    deletePhotoAccountData,
    expirePhotoCandidates,
    removeLatePhotoObjects,
    listPhotoProgress,
  };
}

module.exports = {createPhotoFunctions};
