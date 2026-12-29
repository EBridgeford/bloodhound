// Blind grading of the saved trials, as a Code Mode script for opencode (globals `tools` and `llm`).
//   globalThis.GRADE = { repo: "/path/to/checkout", dir: "/tmp/agent-test" }
// The grader sees the question, the truth and one answer with the tool's traces removed. It never sees
// the arm, the case's recordings or the other answers. Three independent votes; the majority counts.

const cfg = {
  repo: null,
  dir: "/tmp/agent-test",
  model: "claude-agent/opus",
  votes: 3,
  atOnce: 4,
  ...(globalThis.GRADE ?? {}),
}
if (!cfg.repo) throw new Error("set GRADE.repo to the checkout")

const NEUTRAL = [
  [/\bbloodhound(\s+(show|around|diff|query))?\b/gi, "the recording tool"],
  [/\bperf(\s+(stat|report|diff|script|annotate|record|evlist))?\b/gi, "the recording tool"],
  [/\bperf\.data(\.[ab]\d+)?\b|\bstat\.[ab]\.txt\b/gi, "a recording"],
  [/\br\d+(\s*(\.\.|-|,|and)\s*r\d+)*\b/g, "the recorded runs"],
  [/\s*[([]\s*[fwpts]\d+\s*[)\]]/g, ""],
  [/\b[fws]\d+\b/g, "that item"],
  [/\b(cycles|instructions|cache-misses|branch-misses):u\b/g, "$1"],
  [/\bpushed[- ]off([- ](the\s+)?CPU)?\b/gi, "waiting for a CPU"],
  [/\blast sample before\b/gi, "nearest sample"],
]
const neutral = (s) => NEUTRAL.reduce((t, [from, to]) => t.replace(from, to), String(s))

const QUESTION = "Is build B of a program slower than build A, and if so why: which function or place, doing what?"

const SYSTEM =
  "You grade one answer against the known truth. Judge only what the answer says. It is right when it " +
  "contains everything in must_name and does not fall under wrong_if; other wording is fine, and extra " +
  "detail is fine unless it contradicts the cause. For a case with no change it is right only when it says " +
  "B is not slower. A false alarm is an answer that reports a slowdown when the truth is that there is none."

const schema = {
  type: "object",
  additionalProperties: false,
  required: ["reason", "verdict", "false_alarm"],
  properties: {
    reason: { type: "string" },
    verdict: { type: "string", enum: ["right", "wrong"] },
    false_alarm: { type: "boolean" },
  },
}

const grade = async (path) => {
  const id = path.split("/").pop()
  const file = `${cfg.dir}/grades/${id}`
  if (await Bun.file(file).exists()) return "kept"
  const trial = JSON.parse(await Bun.file(path).text())
  let dir = `${cfg.repo}/fixtures/agents/${trial.case}`
  let asked = { question: "compare" }
  for (const set of ["agents-large", "agents-waits"]) {
    const file = Bun.file(`${cfg.repo}/fixtures/${set}/${trial.case}/case.json`)
    if (!(await file.exists())) continue
    dir = `${cfg.repo}/fixtures/${set}/${trial.case}`
    asked = JSON.parse(await file.text())
  }
  const truth = JSON.parse(await Bun.file(`${dir}/truth.json`).text())
  const { case: _, notes: __, ...known } = truth
  const answer = {
    ...(asked.question === "compare" ? { slower: trial.answer.slower } : {}),
    where: neutral(trial.answer.where),
    cause: neutral(trial.answer.cause),
  }
  const prompt = `Question:\n${asked.question === "where" ? asked.ask : QUESTION}\n\nTruth:\n${JSON.stringify(known, null, 1)}\n\nAnswer:\n${JSON.stringify(answer, null, 1)}`
  const votes = await Promise.all(
    Array.from({ length: cfg.votes }, () => llm(prompt, { schema, system: SYSTEM, model: cfg.model, retries: 2 })),
  )
  const most = (test) => votes.filter(test).length * 2 > votes.length
  const saved = {
    right: most((v) => v.verdict === "right"),
    false_alarm: most((v) => v.false_alarm),
    model: cfg.model,
    shown: answer,
    votes,
  }
  await Bun.write(file, JSON.stringify(saved, null, 1))
  return "done"
}

await tools.shell({ command: `mkdir -p '${cfg.dir}/grades'` })
const queue = [...new Bun.Glob("*.json").scanSync({ cwd: `${cfg.dir}/trials`, absolute: true })]
// Random order, so that no run of answers from one arm or case reaches the grader together.
for (let i = queue.length - 1; i > 0; i--) {
  const j = Math.floor(Math.random() * (i + 1))
  ;[queue[i], queue[j]] = [queue[j], queue[i]]
}
const result = { done: 0, kept: 0, failed: [] }
const worker = async () => {
  for (let path = queue.shift(); path; path = queue.shift()) {
    try {
      result[await grade(path)]++
    } catch (error) {
      result.failed.push(`${path.split("/").pop()}: ${String(error.message ?? error).slice(0, 300)}`)
    }
  }
}
await Promise.all(Array.from({ length: cfg.atOnce }, worker))
return result
