'use strict';

const {onCall} = require('firebase-functions/v2/https');
const {onSchedule} = require('firebase-functions/v2/scheduler');
const {FieldValue, Timestamp} = require('firebase-admin/firestore');
const {createHash} = require('node:crypto');
const sharp = require('sharp');
const {requireGoogle, readAccountState, mapUserDataError} = require('./auth_guard');

const FEEDBACK_FAIL_MSG = '意見回饋未送出；請核對帳號狀態、配額及內容後重試。';
const ALLOWED_MODES = new Set(['dailyVision', 'outdoorReplay', 'indoorReplay', 'mall']);
const MAX_EVENTS = 120;
const MAX_EVENTS_BYTES = 64 * 1024;
const MAX_PHOTO_BYTES = 256 * 1024;
const MAX_AUDIO_BYTES = 1024 * 1024;
const MAX_DAILY_SUBMISSIONS = 24;
const RETENTION_DAYS = 30;

function decodeBase64Strict(raw, maxBytes, code) {
  if (
    typeof raw !== 'string' ||
    !raw.length ||
    raw.length > Math.ceil(maxBytes / 3) * 4 ||
    !/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(raw)
  ) {
    throw new Error(code);
  }
  const bytes = Buffer.from(raw, 'base64');
  if (!bytes.length || bytes.length > maxBytes || bytes.toString('base64') !== raw) {
    throw new Error(code);
  }
  return bytes;
}

function validateEvents(events) {
  if (!Array.isArray(events) || events.length > MAX_EVENTS) {
    throw new Error('invalid-argument');
  }
  const clean = events.map(entry => {
    if (!entry || Array.isArray(entry) || typeof entry !== 'object') {
      throw new Error('invalid-argument');
    }
    const keys = Object.keys(entry);
    if (keys.length > 16 || typeof entry.kind !== 'string' || !entry.kind.length || entry.kind.length > 64) {
      throw new Error('invalid-argument');
    }
    const out = {};
    for (const key of keys) {
      if (typeof key !== 'string' || !key.length || key.length > 48) throw new Error('invalid-argument');
      const val = entry[key];
      if (
        val === null ||
        typeof val === 'boolean' ||
        (typeof val === 'number' && Number.isFinite(val)) ||
        (typeof val === 'string' && val.length <= 512)
      ) {
        out[key] = val;
      } else {
        throw new Error('invalid-argument');
      }
    }
    return out;
  });
  if (Buffer.byteLength(JSON.stringify(clean), 'utf8') > MAX_EVENTS_BYTES) {
    throw new Error('invalid-argument');
  }
  return clean;
}

function validateWav(rawBase64) {
  const wav = decodeBase64Strict(rawBase64, MAX_AUDIO_BYTES, 'invalid-audio');
  if (
    wav.length <= 44 ||
    wav.subarray(0, 4).toString('ascii') !== 'RIFF' ||
    wav.subarray(8, 12).toString('ascii') !== 'WAVE'
  ) {
    throw new Error('invalid-audio');
  }
  return wav;
}

async function sanitizePhoto(rawBase64) {
  const bytes = decodeBase64Strict(rawBase64, MAX_PHOTO_BYTES, 'invalid-image');
  if (bytes[0] !== 0xff || bytes[1] !== 0xd8) {
    throw new Error('invalid-image');
  }
  try {
    const image = sharp(bytes, {limitInputPixels: 1280 * 1280, failOn: 'warning'});
    const info = await image.metadata();
    if (info.format !== 'jpeg' || info.width > 1280 || info.height > 1280 || info.pages > 1) {
      throw new Error('invalid-image');
    }
    // 剝除 EXIF/XMP/方向標記並限定邊長，避免未經清洗的原始影像落入儲存區。
    const clean = await image
      .rotate()
      .resize({width: 768, height: 768, fit: 'inside', withoutEnlargement: true})
      .jpeg({quality: 75})
      .toBuffer();
    if (!clean.length || clean.length > MAX_PHOTO_BYTES) {
      throw new Error('invalid-image');
    }
    return clean;
  } catch (_) {
    throw new Error('invalid-image');
  }
}

async function validateFeedbackPayload(data) {
  if (
    !data ||
    !/^[a-f0-9]{32}$/.test(data.feedbackId || '') ||
    !ALLOWED_MODES.has(data.mode) ||
    typeof data.savedAt !== 'string' ||
    !Number.isFinite(Date.parse(data.savedAt))
  ) {
    throw new Error('invalid-argument');
  }
  const events = validateEvents(data.events);
  const photo = data.photoBase64 != null ? await sanitizePhoto(data.photoBase64) : null;
  const audio = data.audioBase64 != null ? validateWav(data.audioBase64) : null;
  const payloadSha256 = createHash('sha256')
    .update(JSON.stringify({mode: data.mode, savedAt: data.savedAt, events}))
    .update(data.photoBase64 || '')
    .update(data.audioBase64 || '')
    .digest('hex');

  return {
    feedbackId: data.feedbackId,
    mode: data.mode,
    savedAt: data.savedAt,
    events,
    photo,
    audio,
    payloadSha256,
  };
}

function createFeedbackFunctions({db, storage, options, isEnabled = () => process.env.FEEDBACK_INTAKE_ENABLED === 'true'}) {
  const feedbackRef = (uid, id) => db.doc(`users/${uid}/feedback/${id}`);
  const photoObjectPath = (uid, id) => `feedback_attachments/${uid}/${id}.jpg`;
  const audioObjectPath = (uid, id) => `feedback_attachments/${uid}/${id}.wav`;

  async function handleSubmitFeedback(request) {
    const uid = requireGoogle(request);
    if (!isEnabled()) throw new Error('failed-precondition');
    const parsed = await validateFeedbackPayload(request.data);
    const ref = feedbackRef(uid, parsed.feedbackId);
    const day = new Date().toISOString().slice(0, 10);
    const quotaRef = db.doc(`users/${uid}/feedbackQuotas/${day}`);

    const existing = await db.runTransaction(async tx => {
      await readAccountState(tx, db, uid);
      const old = await tx.get(ref);
      if (old.exists) {
        if (old.data().payloadSha256 !== parsed.payloadSha256) {
          throw new Error('candidate-conflict');
        }
        return old.data();
      }
      const quotaSnap = await tx.get(quotaRef);
      const count = quotaSnap.data()?.count || 0;
      if (count >= MAX_DAILY_SUBMISSIONS) {
        throw new Error('resource-exhausted');
      }
      tx.set(quotaRef, {count: count + 1, updatedAt: FieldValue.serverTimestamp()}, {merge: true});
      tx.create(ref, {
        schemaVersion: 1,
        ownerUid: uid,
        feedbackId: parsed.feedbackId,
        mode: parsed.mode,
        savedAt: parsed.savedAt,
        events: parsed.events,
        eventCount: parsed.events.length,
        hasPhoto: parsed.photo != null,
        hasAudio: parsed.audio != null,
        photoPath: parsed.photo ? photoObjectPath(uid, parsed.feedbackId) : null,
        audioPath: parsed.audio ? audioObjectPath(uid, parsed.feedbackId) : null,
        payloadSha256: parsed.payloadSha256,
        intakeStatus: 'allocated',
        createdAt: FieldValue.serverTimestamp(),
        updatedAt: FieldValue.serverTimestamp(),
        expiresAt: Timestamp.fromMillis(Date.now() + RETENTION_DAYS * 86400000),
      });
      return null;
    });

    if (existing?.intakeStatus === 'received') {
      return {feedbackId: parsed.feedbackId, status: 'received'};
    }

    const bucket = storage.bucket();
    const uploaded = [];
    try {
      if (parsed.photo) {
        const file = bucket.file(photoObjectPath(uid, parsed.feedbackId));
        try {
          await file.save(parsed.photo, {
            resumable: false,
            contentType: 'image/jpeg',
            preconditionOpts: {ifGenerationMatch: 0},
            metadata: {metadata: {ownerUid: uid, feedbackId: parsed.feedbackId, payloadSha256: parsed.payloadSha256}},
          });
          uploaded.push(file);
        } catch (e) {
          if (Number(e.code) !== 412) throw e;
        }
      }
      if (parsed.audio) {
        const file = bucket.file(audioObjectPath(uid, parsed.feedbackId));
        try {
          await file.save(parsed.audio, {
            resumable: false,
            contentType: 'audio/wav',
            preconditionOpts: {ifGenerationMatch: 0},
            metadata: {metadata: {ownerUid: uid, feedbackId: parsed.feedbackId, payloadSha256: parsed.payloadSha256}},
          });
          uploaded.push(file);
        } catch (e) {
          if (Number(e.code) !== 412) throw e;
        }
      }

      await db.runTransaction(async tx => {
        await readAccountState(tx, db, uid);
        const snap = await tx.get(ref);
        if (!snap.exists || snap.data().payloadSha256 !== parsed.payloadSha256) {
          throw new Error('candidate-conflict');
        }
        tx.update(ref, {
          intakeStatus: 'received',
          updatedAt: FieldValue.serverTimestamp(),
        });
      });
    } catch (e) {
      await Promise.all(uploaded.map(file => file.delete({ignoreNotFound: true})));
      throw e;
    }

    return {feedbackId: parsed.feedbackId, status: 'received'};
  }

  const submitFeedback = onCall(options, async request => {
    try {
      return await handleSubmitFeedback(request);
    } catch (e) {
      throw mapUserDataError(e, FEEDBACK_FAIL_MSG);
    }
  });

  const listFeedbackStatus = onCall(options, async request => {
    try {
      const uid = requireGoogle(request);
      await db.runTransaction(tx => readAccountState(tx, db, uid));
      const docs = await db.collection(`users/${uid}/feedback`).orderBy('createdAt', 'desc').limit(20).get();
      return {
        items: docs.docs.map(doc => ({
          feedbackId: doc.id,
          mode: doc.data().mode,
          intakeStatus: doc.data().intakeStatus,
        })),
      };
    } catch (e) {
      throw mapUserDataError(e, FEEDBACK_FAIL_MSG);
    }
  });

  const expireFeedbackItems = onSchedule(
    {region: 'asia-east2', schedule: 'every 60 minutes', maxInstances: 1},
    async () => {
      const expired = await db
        .collectionGroup('feedback')
        .where('expiresAt', '<=', Timestamp.now())
        .limit(200)
        .get();
      const bucket = storage.bucket();
      for (const doc of expired.docs) {
        const d = doc.data();
        if (!d.ownerUid || !d.feedbackId) continue;
        await Promise.all([
          bucket.file(photoObjectPath(d.ownerUid, d.feedbackId)).delete({ignoreNotFound: true}),
          bucket.file(audioObjectPath(d.ownerUid, d.feedbackId)).delete({ignoreNotFound: true}),
        ]);
        await doc.ref.delete();
      }
    },
  );

  return {
    submitFeedback,
    listFeedbackStatus,
    expireFeedbackItems,
    // 匯出供單元測試直接驗證而不需透過網路或生產開關
    _internals: {
      validateFeedbackPayload,
      handleSubmitFeedback,
      MAX_EVENTS,
      MAX_PHOTO_BYTES,
      MAX_AUDIO_BYTES,
      MAX_DAILY_SUBMISSIONS,
    },
  };
}

module.exports = {createFeedbackFunctions, validateFeedbackPayload};
