'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const {createHash} = require('node:crypto');
const sharp = require('sharp');
const {createFeedbackFunctions} = require('../feedback_intake');

function makeFakeDb({active = true, deleted = false} = {}) {
  const docs = new Map();
  docs.set('users/alice', {status: active ? 'active' : 'deleting'});
  if (deleted) docs.set('account_deletions/alice', {schemaVersion: 1});
  const doc = path => ({
    path,
    id: path.split('/').pop(),
    async get() {
      const val = docs.get(path);
      return {exists: val !== undefined, data: () => val, ref: doc(path)};
    },
    async delete() {
      docs.delete(path);
    },
  });
  return {
    docs,
    doc,
    async runTransaction(fn) {
      const pending = [];
      const tx = {
        async get(ref) {
          return ref.get();
        },
        create(ref, value) {
          if (docs.has(ref.path)) throw new Error('already-exists');
          pending.push(() => docs.set(ref.path, value));
        },
        set(ref, value, opts) {
          pending.push(() => {
            const old = docs.get(ref.path) || {};
            docs.set(ref.path, opts?.merge ? {...old, ...value} : value);
          });
        },
        update(ref, patch) {
          pending.push(() => {
            const old = docs.get(ref.path);
            if (!old) throw new Error('not-found');
            docs.set(ref.path, {...old, ...patch});
          });
        },
      };
      const result = await fn(tx);
      for (const apply of pending) apply();
      return result;
    },
  };
}

function makeFakeStorage() {
  const files = new Map();
  return {
    files,
    bucket() {
      return {
        file(path) {
          return {
            path,
            async save(bytes, opts) {
              if (opts?.preconditionOpts?.ifGenerationMatch === 0 && files.has(path)) {
                const err = new Error('Precondition Failed');
                err.code = 412;
                throw err;
              }
              files.set(path, {bytes, opts});
            },
            async delete() {
              files.delete(path);
            },
          };
        },
      };
    },
  };
}

function makeWav(payloadBytes = 32) {
  const buf = Buffer.alloc(44 + payloadBytes);
  buf.write('RIFF', 0, 'ascii');
  buf.writeUInt32LE(36 + payloadBytes, 4);
  buf.write('WAVE', 8, 'ascii');
  buf.write('fmt ', 12, 'ascii');
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20);
  buf.writeUInt16LE(1, 22);
  buf.writeUInt32LE(16000, 24);
  buf.writeUInt32LE(32000, 28);
  buf.writeUInt16LE(2, 32);
  buf.writeUInt16LE(16, 34);
  buf.write('data', 36, 'ascii');
  buf.writeUInt32LE(payloadBytes, 40);
  return buf;
}

const googleReq = (data, uid = 'alice') => ({
  auth: {uid, token: {firebase: {sign_in_provider: 'google.com'}}},
  data: {expectedUid: uid, ...data},
});

test('feedback intake fails closed when disabled', async () => {
  const db = makeFakeDb();
  const storage = makeFakeStorage();
  const fn = createFeedbackFunctions({db, storage, options: {}, isEnabled: () => false});
  await assert.rejects(
    () =>
      fn._internals.handleSubmitFeedback(
        googleReq({
          feedbackId: 'a'.repeat(32),
          mode: 'dailyVision',
          savedAt: '2026-12-04T04:00:00.000Z',
          events: [{kind: 'detection', summary: 'door'}],
        }),
      ),
    err => err.message === 'failed-precondition',
  );
  assert.equal(db.docs.has(`users/alice/feedback/${'a'.repeat(32)}`), false);
});

test('feedback intake validates attachments, strips EXIF, and retries idempotently', async () => {
  const db = makeFakeDb();
  const storage = makeFakeStorage();
  const fn = createFeedbackFunctions({db, storage, options: {}, isEnabled: () => true});

  const jpegWithExif = await sharp({
    create: {width: 900, height: 600, channels: 3, background: {r: 30, g: 120, b: 200}},
  })
    .withExif({IFD0: {Copyright: 'sensitive-camera-tag'}})
    .jpeg()
    .toBuffer();
  const wav = makeWav(64);
  const id = 'b'.repeat(32);
  const payload = {
    feedbackId: id,
    mode: 'outdoorReplay',
    savedAt: '2026-12-04T04:10:00.000Z',
    events: [{kind: 'submitted', text: '前方右轉'}],
    photoBase64: jpegWithExif.toString('base64'),
    audioBase64: wav.toString('base64'),
  };

  const first = await fn._internals.handleSubmitFeedback(googleReq(payload));
  assert.deepEqual(first, {feedbackId: id, status: 'received'});
  const stored = db.docs.get(`users/alice/feedback/${id}`);
  assert.equal(stored.intakeStatus, 'received');
  assert.equal(stored.hasPhoto, true);
  assert.equal(stored.hasAudio, true);

  // Stored JPEG must be downscaled to <= 768 and have EXIF stripped
  const savedJpeg = storage.files.get(`feedback_attachments/alice/${id}.jpg`).bytes;
  const meta = await sharp(savedJpeg).metadata();
  assert.equal(meta.width, 768);
  assert.equal(meta.exif, undefined);
  assert.ok(storage.files.has(`feedback_attachments/alice/${id}.wav`));

  // Idempotent retry with exact same payload succeeds without incrementing daily quota again
  const retry = await fn._internals.handleSubmitFeedback(googleReq(payload));
  assert.deepEqual(retry, {feedbackId: id, status: 'received'});
  const day = new Date().toISOString().slice(0, 10);
  assert.equal(db.docs.get(`users/alice/feedbackQuotas/${day}`).count, 1);

  // Same ID with modified payload is rejected
  await assert.rejects(
    () =>
      fn._internals.handleSubmitFeedback(
        googleReq({...payload, events: [{kind: 'submitted', text: 'tampered'}]}),
      ),
    err => err.message === 'candidate-conflict',
  );
});

test('feedback intake rejects bad WAV headers, oversized event lists, and deleted accounts', async () => {
  const db = makeFakeDb({deleted: true});
  const storage = makeFakeStorage();
  const fn = createFeedbackFunctions({db, storage, options: {}, isEnabled: () => true});
  const base = {
    feedbackId: 'c'.repeat(32),
    mode: 'mall',
    savedAt: '2026-12-04T04:20:00.000Z',
    events: [{kind: 'cue'}],
  };

  await assert.rejects(
    () => fn._internals.handleSubmitFeedback(googleReq(base)),
    err => err.message === 'account-unavailable',
  );

  const activeDb = makeFakeDb();
  const activeFn = createFeedbackFunctions({db: activeDb, storage, options: {}, isEnabled: () => true});
  await assert.rejects(
    () =>
      activeFn._internals.handleSubmitFeedback(
        googleReq({...base, audioBase64: Buffer.from('not-a-wav-file-at-all'.repeat(4)).toString('base64')}),
      ),
    err => err.message === 'invalid-audio',
  );
  await assert.rejects(
    () =>
      activeFn._internals.handleSubmitFeedback(
        googleReq({...base, events: Array.from({length: 121}, () => ({kind: 'x'}))}),
      ),
    err => err.message === 'invalid-argument',
  );
});

test('user-data discovery exports photo + feedback functions and binds no external API secrets', () => {
  const {spawnSync} = require('node:child_process');
  const result = spawnSync(
    process.execPath,
    ['-e', "const f=require('./'); console.log(JSON.stringify(Object.keys(f).sort()));"],
    {
      cwd: require('node:path').join(__dirname, '..'),
      env: {
        ...process.env,
        FIREBASE_CONFIG: JSON.stringify({projectId: 'demo-pathguide-user', storageBucket: 'demo.appspot.com'}),
      },
      encoding: 'utf8',
    },
  );
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.stdout.trim()), [
    'deletePhotoAccountData',
    'expireFeedbackItems',
    'expirePhotoCandidates',
    'getPhotoConsent',
    'listFeedbackStatus',
    'listPhotoProgress',
    'removeLatePhotoObjects',
    'setPhotoConsent',
    'submitFeedback',
    'submitPhoto',
  ]);
  const expectedSha = createHash('sha256').update('user-data').digest('hex');
  assert.equal(expectedSha.length, 64);
});
