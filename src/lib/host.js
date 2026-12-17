let info;

function workspace() {
  if (typeof globalThis.__zembedHost !== "function") return undefined;
  return info ??= globalThis.__zembedHost("info", null);
}

function connected() {
  return workspace()?.connected === true;
}

// A file system error arrives as its Node code and throws as Node throws it.
function ask(request) {
  const answer = globalThis.__zembedHost("fs", request);
  if (typeof answer?.error !== "string") return answer;
  const errno = { ENOENT: -2, EEXIST: -17, EXDEV: -18, ENOTDIR: -20, EISDIR: -21 }[answer.error] ??
    { ENOTEMPTY: -39, ELOOP: -40, EBUSY: -16, EAGAIN: -11 }[answer.error];
  const path = request.from ?? request.path;
  let message = answer.error + ": " + request.op + " '" + path + "'";
  // A backend still loads the path. Only an asynchronous call can wait for it.
  if (answer.error === "EAGAIN") message += " has not loaded yet: read it through node:fs/promises, or preload it";
  if (request.to !== undefined) message += " -> '" + request.to + "'";
  const error = new Error(message);
  Object.assign(error, { code: answer.error, errno, syscall: request.op, path });
  if (request.to !== undefined) error.dest = request.to;
  throw error;
}
