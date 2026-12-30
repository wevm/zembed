; The module that `link --self-test` edits, links, and runs.
target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-unknown"

; Two words, the product first and then the exclusive or.
define hidden fastcc noundef { i64, i64 } @both(i64 noundef %a, i64 %b) unnamed_addr #0 {
  %low = mul i64 %a, %b
  %high = xor i64 %a, %b
  %r0 = insertvalue { i64, i64 } poison, i64 %low, 0
  %r1 = insertvalue { i64, i64 } %r0, i64 %high, 1
  ret { i64, i64 } %r1
}

; Uses the low word in a comparison and then adds the high word. LLVM 22's `experimental-mv` ABI
; reads the high word before the call that returns it.
define i64 @digit(i64 %a) {
  %r = call fastcc { i64, i64 } @both(i64 %a, i64 10)
  %low = extractvalue { i64, i64 } %r, 0
  %high = extractvalue { i64, i64 } %r, 1
  %over = icmp ugt i64 %low, 9223372036854775801
  %more = zext i1 %over to i64
  %sum = add i64 %high, %more
  ret i64 %sum
}

; Two calls whose results mix, so a second word read late is the wrong one.
define i64 @mixed(i64 %a, i64 %b) {
  %r = call fastcc { i64, i64 } @both(i64 %a, i64 %b)
  %s = tail call fastcc { i64, i64 } @both(i64 %b, i64 5)
  %rh = extractvalue { i64, i64 } %r, 1
  %sh = extractvalue { i64, i64 } %s, 1
  %d = sub i64 %rh, %sh
  ret i64 %d
}

define hidden fastcc i1 @above(i8 noundef range(i8 0, -1) %a, i8 %b) #1 {
  %c = icmp ugt i8 %a, %b
  ret i1 %c
}

define i32 @compare(i32 %a) {
  %n = trunc i32 %a to i8
  %c = call fastcc i1 @above(i8 %n, i8 -56)
  %z = zext i1 %c to i32
  ret i32 %z
}

; Moves a header of 5 to 6 through a slot, as Blood does, and returns the sum of its fields.
define hidden fastcc void @__blood_buf_cow_test(ptr nonnull %h, i64 %n) #1 {
  %p = getelementptr inbounds nuw i8, ptr %h, i32 16
  %l = getelementptr inbounds nuw i8, ptr %h, i32 8
  %old = load i64, ptr %l, align 8
  %new = add i64 %old, %n
  store i64 %new, ptr %p, align 8
  ret void
}

define i64 @moved(i64 %n) {
entry:
  %slot = alloca [24 x i8], align 8
  %room = alloca [32 x i8], align 8
  %place = getelementptr inbounds nuw i8, ptr %room, i32 4
  %length = getelementptr inbounds nuw i8, ptr %slot, i32 8
  br label %copy

copy:
  call void @llvm.lifetime.start.p0(ptr nonnull %slot)
  store i64 0, ptr %slot, align 8
  store ptr null, ptr %slot, align 8, !noalias !0
  store i64 %n, ptr %length, align 8
  %capacity = getelementptr inbounds nuw i8, ptr %slot, i32 16
  store i64 0, ptr %capacity, align 8
  call fastcc void @__blood_buf_cow_test(ptr nonnull %slot, i64 %n)
  %a = load ptr, ptr %slot, align 8
  %b = insertvalue { ptr, i64, i64 } poison, ptr %a, 0
  %c = load i64, ptr %length, align 8
  %d = insertvalue { ptr, i64, i64 } %b, i64 %c, 1
  %e = load i64, ptr %capacity, align 8
  %f = insertvalue { ptr, i64, i64 } %d, i64 %e, 2
  call void @llvm.lifetime.end.p0(ptr nonnull %slot)
  store { ptr, i64, i64 } %f, ptr %place, align 8
  %at = getelementptr inbounds nuw i8, ptr %place, i32 16
  %cap = load i64, ptr %at, align 8
  %at8 = getelementptr inbounds nuw i8, ptr %place, i32 8
  %len = load i64, ptr %at8, align 8
  %sum = add i64 %cap, %len
  ret i64 %sum
}

declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)

; Waits for a lock that no other thread opens.
define hidden fastcc void @"blood$std.sync.mutex_lock_slow_inner$0"(i32 %at) #1 {
entry:
  %done = icmp eq i32 %at, 0
  br i1 %done, label %free, label %held

held:
  ret void

free:
  ret void
}

; Records a failed check before it stops.
@record = internal global i32 0
define hidden void @__blood_trap_test(ptr readonly captures(address_is_null) %site) local_unnamed_addr #1 {
  store volatile i32 1, ptr @record
  call void @llvm.trap()
  unreachable
}

define i32 @checked(i32 %a) {
entry:
  %bad = icmp ugt i32 %a, 9
  br i1 %bad, label %stop, label %go

stop:
  call void @__blood_trap_test(ptr null) #1
  unreachable

go:
  %recorded = load volatile i32, ptr @record
  ret i32 %recorded
}

define void @locked(i32 %at) {
  call fastcc void @"blood$std.sync.mutex_lock_slow_inner$0"(i32 %at)
  ret void
}

@freed = internal global i64 0

define hidden fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %pointer) #1 {
  %old = load i64, ptr @freed
  %new = add i64 %old, %pointer
  store i64 %new, ptr @freed
  ret void
}

; Frees a buffer that has a capacity, and returns the sum of the pointers freed so far.
define i64 @dropped(i64 %pointer, i64 %capacity) {
entry:
  %big = icmp ugt i64 %pointer, 100
  br i1 %big, label %out, label %test

test:                                             ; preds = %entry
  %empty = icmp eq i64 %capacity, 0
  br i1 %empty, label %out, label %free

free:                                             ; preds = %test
  tail call fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %pointer) #1
  br label %out

out:                                              ; preds = %free, %test, %entry
  %scale = phi i64 [ 0, %entry ], [ 1, %free ], [ 1, %test ]
  %sum = load i64, ptr @freed
  %scaled = mul i64 %sum, %scale
  ret i64 %scaled
}

; A value after the drop tells whether it ran, so this one stays as it is.
define i64 @told(i64 %pointer, i64 %capacity) {
entry:
  %empty = icmp eq i64 %capacity, 0
  br i1 %empty, label %out, label %free

free:                                             ; preds = %entry
  tail call fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %pointer) #1
  br label %out

out:                                              ; preds = %free, %entry
  %ran = phi i64 [ 1, %free ], [ 0, %entry ]
  ret i64 %ran
}

; The same, for a pointer and a capacity in one header.
define i64 @dropped_header(i64 %pointer, i64 %capacity) {
entry:
  %header = alloca [24 x i8], align 8
  store i64 %pointer, ptr %header, align 8
  %place = getelementptr inbounds nuw i8, ptr %header, i32 16
  store i64 %capacity, ptr %place, align 8
  br label %test

test:                                             ; preds = %entry
  %held = load i64, ptr %place, align 8
  %empty = icmp eq i64 %held, 0
  br i1 %empty, label %out, label %free

free:                                             ; preds = %test
  %old = load ptr, ptr %header, align 8
  %address = ptrtoint ptr %old to i32
  %wide = zext i32 %address to i64
  tail call fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %wide) #1
  br label %out

out:                                              ; preds = %free, %test
  %sum = load i64, ptr @freed
  ret i64 %sum
}

attributes #0 = { noinline nounwind willreturn memory(none) }
attributes #1 = { noinline nounwind }
!0 = !{}
