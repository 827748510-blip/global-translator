// Serial loopback queue for the extension service worker.
// Page translate and video-cue translate share one Ollama/bridge process, so
// requests stay one-at-a-time. Video cues jump ahead of queued page batches
// (not the in-flight call) so a busy YouTube comments pass cannot starve the
// overlay. Failures never cancel playback; this file only orders fetches.
(function (root) {
  function createBridgeQueue(options) {
    const maxSize = (options && Number.isFinite(options.maxSize) && options.maxSize > 0)
      ? Math.floor(options.maxSize)
      : 64;
    const items = [];
    const jobByPromise = new WeakMap();
    let busy = false;
    let activeJob = null;

    function abortJobController(job) {
      if (!job || job.aborted) return false;
      job.aborted = true;
      if (job.controller && typeof job.controller.abort === "function") {
        try { job.controller.abort(); } catch (_error) {}
        return true;
      }
      return false;
    }

    function cancelJobInternal(job) {
      if (!job) return false;
      const idx = items.indexOf(job);
      if (idx !== -1) {
        items.splice(idx, 1);
        job.reject(new Error("tab cancelled"));
        return true;
      }
      if (activeJob === job) {
        return abortJobController(job);
      }
      return false;
    }

    function enqueue(work, lane, tabId) {
      let createdJob = null;
      const promise = new Promise((resolve, reject) => {
        const hasTab = tabId !== undefined && tabId !== null;
        const job = {
          work,
          lane: lane === "video" ? "video" : "page",
          tabIds: hasTab ? new Set([tabId]) : new Set(),
          hasAnonymousSubscriber: !hasTab,
          controller: null,
          aborted: false,
          resolve,
          reject
        };
        createdJob = job;
        if (items.length >= maxSize) {
          let evictIndex = -1;
          for (let i = 0; i < items.length; i++) {
            if (items[i].lane === "page") {
              evictIndex = i;
              break;
            }
          }
          if (evictIndex === -1 && job.lane === "video" && items.length > 0) {
            evictIndex = 0;
          }
          if (evictIndex === -1) {
            reject(new Error("bridge queue full"));
            return;
          }
          const evicted = items.splice(evictIndex, 1)[0];
          if (evicted) evicted.reject(new Error("bridge queue full"));
        }
        if (job.lane === "video") {
          let i = 0;
          while (i < items.length && items[i].lane === "video") i++;
          items.splice(i, 0, job);
        } else {
          items.push(job);
        }
        pump();
      });
      if (createdJob) {
        jobByPromise.set(promise, createdJob);
      }
      return promise;
    }

    function attachTab(promise, tabId) {
      const job = jobByPromise.get(promise);
      if (!job) return false;
      if (tabId === undefined || tabId === null) {
        job.hasAnonymousSubscriber = true;
      } else {
        job.tabIds.add(tabId);
      }
      return true;
    }

    function detachTab(promise, tabId) {
      const job = jobByPromise.get(promise);
      if (!job) return false;
      if (tabId === undefined || tabId === null) return false;
      if (!job.tabIds.delete(tabId)) return false;
      if (job.tabIds.size === 0 && !job.hasAnonymousSubscriber) {
        return cancelJobInternal(job);
      }
      return false;
    }

    function cancelJob(promise) {
      const job = jobByPromise.get(promise);
      return cancelJobInternal(job);
    }

    function cancelByTab(tabId) {
      if (tabId === undefined || tabId === null) return 0;
      let removed = 0;
      for (let i = items.length - 1; i >= 0; i--) {
        const job = items[i];
        if (!job.tabIds.delete(tabId)) continue;
        if (job.tabIds.size === 0 && !job.hasAnonymousSubscriber) {
          items.splice(i, 1);
          removed++;
          job.reject(new Error("tab cancelled"));
        }
      }
      if (activeJob && activeJob.tabIds.delete(tabId)) {
        if (activeJob.tabIds.size === 0 && !activeJob.hasAnonymousSubscriber) {
          if (abortJobController(activeJob)) {
            removed++;
          }
        }
      }
      return removed;
    }

    function size() {
      return items.length;
    }

    function pump() {
      if (busy) return;
      const job = items.shift();
      if (!job) return;
      busy = true;
      activeJob = job;
      const controller = typeof AbortController === "function" ? new AbortController() : null;
      job.controller = controller;
      if (job.aborted && controller) {
        try { controller.abort(); } catch (_error) {}
      }
      Promise.resolve()
        .then(() => job.work(controller ? controller.signal : undefined))
        .then(job.resolve, job.reject)
        .finally(() => {
          if (activeJob === job) {
            activeJob = null;
          }
          busy = false;
          pump();
        });
    }

    return { enqueue, attachTab, detachTab, cancelJob, cancelByTab, size };
  }

  const api = { createBridgeQueue };
  root.GlobalTranslatorBridgeQueue = api;
  if (typeof module !== "undefined" && module.exports) {
    module.exports = api;
  }
})(typeof globalThis !== "undefined" ? globalThis : this);
