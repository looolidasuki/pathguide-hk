'use strict';

const {initializeApp} = require('firebase-admin/app');
const {getFirestore} = require('firebase-admin/firestore');
const {getStorage} = require('firebase-admin/storage');
const {createPhotoFunctions} = require('./photo_functions');
const {createFeedbackFunctions} = require('./feedback_intake');

initializeApp();
const db = getFirestore();
const storage = getStorage();
const options = {
  region: 'asia-east2',
  enforceAppCheck: true,
  maxInstances: 2,
  concurrency: 4,
  memory: '512MiB',
  timeoutSeconds: 60,
};

const {submitFeedback, listFeedbackStatus, expireFeedbackItems} = createFeedbackFunctions({
  db,
  storage,
  options,
});

Object.assign(
  exports,
  createPhotoFunctions({db, storage, options}),
  {submitFeedback, listFeedbackStatus, expireFeedbackItems},
);
