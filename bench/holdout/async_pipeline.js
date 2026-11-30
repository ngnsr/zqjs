// Holdout benchmark: Batched async/await + Promise.all + try/catch microtask pipeline.
// Exercises Promise allocation, microtask scheduling, async functions, and exception recovery.
const _print = typeof print === "function" ? print : console.log;

function makeRng(seed) {
  let s = seed | 0;
  return function next() {
    s = (s + 0x6d2b79f5) | 0;
    let t = Math.imul(s ^ (s >>> 15), 1 | s);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0);
  };
}

class PipelineError extends Error {
  constructor(code, payload) {
    super("stage-fail-" + code);
    this.code = code;
    this.payload = payload;
  }
}

async function stageIngest(job) {
  const token = await Promise.resolve((job.id * 2654435761) >>> 0);
  if ((job.flags & 7) === 0) {
    throw new PipelineError(1, token ^ job.seed);
  }
  return { id: job.id, value: (token ^ job.seed) >>> 0, retries: 0 };
}

async function stageRecover(job, err) {
  const fallback = await Promise.resolve((err.payload + err.code * 97 + job.id) >>> 0);
  if ((job.flags & 31) === 0) {
    throw new PipelineError(2, fallback ^ 0xa5a5a5a5);
  }
  return { id: job.id, value: fallback, retries: 1 };
}

async function stageTransform(record) {
  const a = await Promise.resolve(Math.imul(record.value ^ 0x45d9f3b, 0x01000193) >>> 0);
  const b = await Promise.resolve(((a >>> 16) ^ (a << 5) ^ record.id) >>> 0);
  return { id: record.id, value: b, retries: record.retries };
}

async function stageCommit(record) {
  const ack = await Promise.resolve((record.value + record.retries * 131) >>> 0);
  return Math.imul(ack ^ (record.id * 31), 0x01000193) >>> 0;
}

async function processJob(job) {
  let record;
  try {
    record = await stageIngest(job);
  } catch (err) {
    try {
      record = await stageRecover(job, err);
    } catch (err2) {
      return (err2.payload ^ (job.id * 17)) >>> 0;
    }
  }
  const transformed = await stageTransform(record);
  return await stageCommit(transformed);
}

(async function main() {
  const rng = makeRng(0x2468ace0);
  const BATCHES = 2000;
  const BATCH_SIZE = 16;

  let checksum = 0x811c9dc5;
  let jobId = 1;

  for (let b = 0; b < BATCHES; b++) {
    const jobs = new Array(BATCH_SIZE);
    for (let i = 0; i < BATCH_SIZE; i++) {
      jobs[i] = {
        id: jobId++,
        seed: rng(),
        flags: rng() & 0xff,
      };
    }
    const results = await Promise.all(jobs.map(processJob));
    for (let i = 0; i < results.length; i++) {
      checksum = Math.imul(checksum ^ results[i], 0x01000193) >>> 0;
    }
  }

  _print("RESULT " + checksum);
})();
