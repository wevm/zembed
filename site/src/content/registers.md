# How calls preserve local variables

Each call occupies a frame on a shared stack. To find a variable, the interpreter adds its register number to the frame’s base. Two functions can both use register zero without sharing a value.

A snapshot captures the active frames. When a nested call resumes, the caller still has its own variables. The host does not need to rebuild the call chain.

> **Further reading**
>
> [Register stack](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/specs/005-register-stack) and [function calls](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/specs/006-function-calls).
