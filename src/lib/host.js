let info;

function workspace() {
  if (typeof globalThis.__zembedHost !== "function") return undefined;
  return info ??= globalThis.__zembedHost("info", null);
}

function connected() {
  return workspace()?.connected === true;
}

function ask(request) {
  return globalThis.__zembedHost("fs", request);
}
