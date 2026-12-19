
const modules = {
  assert,
  "assert/strict": assert.strict,
  buffer,
  child_process: childProcess,
  crypto,
  events: EventEmitter,
  fs,
  "fs/promises": fs.promises,
  module,
  os,
  path,
  "path/posix": path,
  process,
  querystring,
  string_decoder: stringDecoder,
  timers,
  "timers/promises": timersPromises,
  url,
  util,
  zlib,
};

function bare(id) {
  if (typeof id !== "string") {
    const error = new TypeError("The \"id\" argument must be of type string. Received " + (id === null ? "null" : typeof id));
    error.code = "ERR_INVALID_ARG_TYPE";
    throw error;
  }
  const name = id.startsWith("node:") ? id.slice(5) : id;
  if (!Object.prototype.hasOwnProperty.call(modules, name)) {
    const error = new Error(id.startsWith("node:") ? "No such built-in module: " + id : "Cannot find module '" + id + "'");
    error.code = id.startsWith("node:") ? "ERR_UNKNOWN_BUILTIN_MODULE" : "MODULE_NOT_FOUND";
    throw error;
  }
  return name;
}

function require(id) {
  return modules[bare(id)];
}
require.resolve = (id) => bare(id);
require.cache = Object.create(null);

const namespaces = new Map();
// Sort and freeze plain export tables in the image. A require() caller can change the
// exports before the first import, so check the current enumerable keys and values first.
const templates = new Map();
for (const value of Object.values(modules)) {
  if (value === timers || value === fs || value === fs.promises || value === EventEmitter || value === process || templates.has(value)) continue;
  const keys = Object.keys(value);
  if (keys.some(key => !Object.hasOwn(Object.getOwnPropertyDescriptor(value, key), "value"))) continue;
  templates.set(value, { keys, namespace: makeNamespace(value, value) });
}
function makeNamespace(named, value) {
  const namespace = Object.create(null);
  for (const key of [...Object.keys(named), "default"].sort()) {
    namespace[key] = key === "default" ? value : named[key];
  }
  Object.defineProperty(namespace, Symbol.toStringTag, {value: "Module"});
  return Object.freeze(namespace);
}
function sameExports(template, named) {
  if (!template) return false;
  const keys = Object.keys(named);
  if (keys.length !== template.keys.length) return false;
  for (let i = 0; i < keys.length; i++) {
    const key = keys[i];
    if (key !== template.keys[i] || !Object.is(named[key], template.namespace[key])) return false;
  }
  return true;
}
globalThis.__zembedImport = async id => builtinNamespace(id);
globalThis.__zembedImport.link = builtinNamespace;
function builtinNamespace(id) {
  const value = modules[bare(String(id))];
  if (!namespaces.has(value)) {
    const named = { ...value };
    if (value === timers) Object.assign(named, { Timeout, Immediate });
    if (value === fs || value === fs.promises) named.FileHandle = FileHandle;
    if (value === fs) for (const key of ["F_OK", "R_OK", "W_OK", "X_OK"]) delete named[key];
    if (value === EventEmitter) delete named.captureRejections;
    if (value === process) {
      for (const key of ["binding", "memoryUsage", "features", "config", "kill", "cpuUsage", "exitCode", "title", "abort"]) delete named[key];
    }
    const template = templates.get(value);
    namespaces.set(value, sameExports(template, named) ? template.namespace : makeNamespace(named, value));
  }
  return namespaces.get(value);
}

const { setInterval, clearInterval, setImmediate, clearImmediate } = timers;
const globals = { Buffer, process, global: globalThis, setInterval, clearInterval, setImmediate, clearImmediate, require };
for (const name of Object.keys(globals)) {
  Object.defineProperty(globalThis, name, { value: globals[name], writable: true, configurable: true, enumerable: false });
}
