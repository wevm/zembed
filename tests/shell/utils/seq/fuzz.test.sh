# seq: cases from differential fuzzing (tools/shellgen.zig).

#### numbers with an exponent
## expect: gnu (BSD seq formats with %g)
seq 1e2 1e2; seq 2.5e0; seq 1 1e-1 1.3; seq -w 8 1e1; seq 1.0 1e0 2
