#!/usr/bin/env node
"use strict";

const assert = require("node:assert/strict");
const { createBridgeQueue } = require("./bridge-queue");

function assertEqual(actual, expected, label) {
  if (actual !== expected) {
    throw new Error(label + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
  }
}

(async () => {
  const order = [];
  const q = createBridgeQueue();
  let releasePage;
  let pageStarted;
  const pageReady = new Promise((resolve) => { pageStarted = resolve; });
  const page1 = q.enqueue(() => new Promise((resolve) => {
    order.push("page-start");
    pageStarted();
    releasePage = resolve;
  }), "page");
  await pageReady;
  const page2 = q.enqueue(() => {
    order.push("page2");
  }, "page");
  const video = q.enqueue(() => {
    order.push("video");
  }, "video");
  assertEqual(order.join(","), "page-start", "in-flight page translate is not cancelled");
  releasePage();
  await Promise.all([page1, page2, video]);
  assertEqual(order.join(","), "page-start,video,page2", "video cue cuts in before queued page batches");

  const fifo = [];
  const q2 = createBridgeQueue();
  await Promise.all([
    q2.enqueue(() => { fifo.push("v1"); }, "video"),
    q2.enqueue(() => { fifo.push("v2"); }, "video")
  ]);
  assertEqual(fifo.join(","), "v1,v2", "video lane stays fifo among itself");

  let releaseCap;
  const capQueue = createBridgeQueue({ maxSize: 2 });
  const capRan = [];
  const capHold = capQueue.enqueue(
    () => new Promise((resolve) => {
      capRan.push("hold");
      releaseCap = resolve;
    }),
    "page",
    10
  );
  const evicted = capQueue.enqueue(() => { capRan.push("p1"); }, "page", 10)
    .then(() => "ok", (err) => "err:" + err.message);
  const kept = capQueue.enqueue(() => { capRan.push("p2"); }, "page", 20);
  const vip = capQueue.enqueue(() => { capRan.push("v"); }, "video", 20);
  assertEqual(capQueue.size(), 2, "queue enforces maxSize");
  assertEqual(await evicted, "err:bridge queue full", "oldest page job is evicted on overflow");
  assertEqual(capQueue.cancelByTab(99), 0, "cancelByTab ignores unknown tab");
  assertEqual(capQueue.cancelByTab(20), 2, "cancelByTab removes queued jobs for tab 20");
  await Promise.all([
    kept.then(() => assert(false, "cancelled tab job must reject"), () => {}),
    vip.then(() => assert(false, "cancelled video job must reject"), () => {})
  ]);
  releaseCap();
  await capHold;
  assertEqual(capRan.join(","), "hold", "only in-flight job executes after overflow & tab cancel");

  // P2-7: cancelByTab aborts in-flight AbortController signal and frees serial slot immediately.
  const abortQueue = createBridgeQueue();
  let abortedSignal = null;
  let startedResolve;
  const started = new Promise((resolve) => { startedResolve = resolve; });
  const inFlight = abortQueue.enqueue((signal) => new Promise((resolve, reject) => {
    abortedSignal = signal;
    startedResolve();
    signal.addEventListener("abort", () => reject(new Error("aborted")));
  }), "page", 42);
  let nextRan = false;
  const nextJob = abortQueue.enqueue(() => {
    nextRan = true;
    return "next-ok";
  }, "page", 43);
  await started;
  assert.equal(abortedSignal.aborted, false, "signal starts not aborted");
  assert.equal(abortQueue.cancelByTab(42), 1, "cancelByTab aborts sole-owner active job");
  assert.equal(abortedSignal.aborted, true, "in-flight signal is aborted immediately");
  await assert.rejects(inFlight, /aborted/);
  assert.equal(await nextJob, "next-ok", "next queued job runs immediately after abort");
  assert.equal(nextRan, true);

  // P1-EXT-5: multi-tab shared job survives single-tab cancellation until all tabs detach.
  const sharedQueue = createBridgeQueue();
  let sharedSignal = null;
  let sharedResolve;
  let sharedStartedResolve;
  const sharedStarted = new Promise((resolve) => { sharedStartedResolve = resolve; });
  const sharedJob = sharedQueue.enqueue((signal) => new Promise((resolve, reject) => {
    sharedSignal = signal;
    sharedResolve = resolve;
    sharedStartedResolve();
    signal.addEventListener("abort", () => reject(new Error("shared-aborted")));
  }), "page", 100);
  sharedQueue.attachTab(sharedJob, 200);
  await sharedStarted;
  assert.equal(sharedQueue.cancelByTab(100), 0, "cancelling tab 100 does not abort shared job still needed by tab 200");
  assert.equal(sharedSignal.aborted, false, "shared signal remains active while tab 200 waits");
  sharedResolve("shared-result");
  assert.equal(await sharedJob, "shared-result");

  // Cancelling both shared tabs aborts the in-flight job.
  let bothSignal = null;
  let bothStartedResolve;
  const bothStarted = new Promise((resolve) => { bothStartedResolve = resolve; });
  const bothJob = sharedQueue.enqueue((signal) => new Promise((_resolve, reject) => {
    bothSignal = signal;
    bothStartedResolve();
    signal.addEventListener("abort", () => reject(new Error("both-aborted")));
  }), "page", 300);
  sharedQueue.attachTab(bothJob, 301);
  await bothStarted;
  assert.equal(sharedQueue.detachTab(bothJob, 300), false, "first detach keeps job alive");
  assert.equal(bothSignal.aborted, false);
  assert.equal(sharedQueue.detachTab(bothJob, 301), true, "last detach aborts in-flight job");
  assert.equal(bothSignal.aborted, true);
  await assert.rejects(bothJob, /both-aborted/);

  console.log("extension/bridge-queue.test.js ok");
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
