// What the C half of the library (`abi.c`) and its Blood half (`capi.blood`) call in each other.
// Handles and addresses cross as 64-bit numbers on every target.
#ifndef ZEMBED_SHIM_H
#define ZEMBED_SHIM_H

#include "../../include/zembed.h"

#define ZB_CLOCK 1u
#define ZB_NUMBER 2u
#define ZB_BYTES 4u
#define ZB_FILES 8u
#define ZB_STORE 16u

int32_t zb_open(const uint8_t *options, size_t options_len, uint64_t host, uint32_t serves, uint32_t slots, uint64_t *out);
int32_t zb_scope(uint64_t view, const uint8_t *options, size_t options_len, uint64_t *out);
void zb_close(uint64_t view);
void zb_revoke(uint64_t view);
void zb_release(uint64_t view);
int32_t zb_capabilities(uint64_t view, uint64_t reply);
int32_t zb_refusal(uint64_t view, uint64_t reply);
int32_t zb_fs(uint64_t view, uint32_t binary, const uint8_t *action, size_t action_len, const uint8_t *input, size_t input_len,
              const uint8_t *data, size_t data_len, uint64_t reply);
int32_t zb_fs_read(uint64_t view, const uint8_t *path, size_t path_len, uint64_t offset, uint32_t length, uint64_t reserve, uint64_t out);
int32_t zb_fs_readdir(uint64_t view, const uint8_t *path, size_t path_len, uint64_t reserve, uint64_t out);
int32_t zb_fs_write(uint64_t view, uint32_t mode, const uint8_t *path, size_t path_len, const uint8_t *data, size_t data_len, uint64_t out);
int32_t zb_fs_stat(uint64_t view, const uint8_t *path, size_t path_len, uint32_t follow, uint64_t out);
int32_t zb_backend_answer(uint64_t view, uint32_t op, const uint8_t *path, size_t path_len, const uint8_t *arg, size_t arg_len,
                          uint32_t code, const uint8_t *reply, size_t reply_len);
int32_t zb_spawn(uint64_t view, const uint8_t *source, size_t source_len, const uint8_t *options, size_t options_len,
                 uint64_t previous, uint64_t *out);
int32_t zb_restore(uint64_t view, const uint8_t *snapshot, size_t snapshot_len, const uint8_t *options, size_t options_len, uint64_t *out);
void zb_job_release(uint64_t job);
int32_t zb_job_state(uint64_t job, uint32_t incremental, uint64_t reply);
int32_t zb_job_resolve(uint64_t job, uint32_t id, const uint8_t *value, size_t value_len, double now);
int32_t zb_job_reject(uint64_t job, uint32_t id, const uint8_t *message, size_t message_len, double now);
int32_t zb_job_proceed(uint64_t job);
int32_t zb_job_snapshot(uint64_t job, uint64_t reply);
int32_t zb_job_checkpoint(uint64_t job, uint64_t reply);
int32_t zb_restore_checkpoint(uint64_t view, const uint8_t *language, size_t language_len, const uint8_t *checkpoint,
                              size_t checkpoint_len, const uint8_t *replies, size_t replies_len, uint64_t *out);
int32_t zb_job_answers(uint64_t job, uint64_t reply);
int32_t zb_declarations(uint64_t view, uint64_t reply);
int32_t zb_exec(uint64_t view, const uint8_t *source, size_t source_len, const uint8_t *options, size_t options_len, uint64_t *out);
int32_t zb_sh(uint64_t view, const uint8_t *source, size_t source_len, uint64_t *out);
int32_t zb_py(uint64_t view, const uint8_t *source, size_t source_len, const uint8_t *options, size_t options_len, uint64_t *out);
int32_t zb_sh_inspect(uint64_t view, const uint8_t *source, size_t source_len, const uint8_t *options, size_t options_len, uint64_t reply);
int32_t zb_invoke(uint64_t view, const uint8_t *name, size_t name_len, const uint8_t *input, size_t input_len, uint64_t *out);
int32_t zb_job_step(uint64_t job, uint64_t reply);
int32_t zb_job_settle(uint64_t job, uint64_t token, const uint8_t *reply, size_t reply_len);
int32_t zb_job_result(uint64_t job, uint64_t reply);
int32_t zb_job_cancel(uint64_t job);
int32_t zb_session_create(uint64_t view, const uint8_t *options, size_t options_len, uint64_t *out);
int32_t zb_session_restore(uint64_t view, const uint8_t *snapshot, size_t snapshot_len, const uint8_t *options, size_t options_len,
                           uint64_t *out);
int32_t zb_session_exec(uint64_t session, const uint8_t *source, size_t source_len, const uint8_t *options, size_t options_len,
                        uint64_t *out);
int32_t zb_session_spawn(uint64_t session, const uint8_t *source, size_t source_len, const uint8_t *options, size_t options_len,
                         uint64_t *out);
int32_t zb_session_snapshot(uint64_t session, uint64_t reply);
int32_t zb_session_current(uint64_t session, uint64_t *out);
int32_t zb_session_close(uint64_t session);
void zb_session_release(uint64_t session);
int32_t zb_live_claim(uint64_t view, const uint8_t *mount, size_t mount_len, uint64_t *out);
void zb_live_release(uint64_t live);
int32_t zb_live_execute(uint64_t live, const uint8_t *requests, size_t requests_len, uint64_t reply);
int32_t zb_live_decide(uint32_t flags, uint32_t record);
int32_t zb_libraries(uint64_t reply);
int32_t zb_images_check(const uint8_t *image, size_t image_len);
int32_t zb_images_build(const uint8_t *scripts, size_t scripts_len, uint64_t reply);

int32_t zb_store_open(const uint8_t *key, size_t key_len, uint32_t external, uint64_t *out);
int32_t zb_store_sqlite(const uint8_t *path, size_t path_len, const uint8_t *key, size_t key_len, uint64_t *out);
void zb_store_release(uint64_t store);
int32_t zb_store_head(uint64_t store, const uint8_t *id, size_t id_len, uint64_t token, const uint8_t *bytes, size_t len, uint32_t present);
int32_t zb_store_block(uint64_t store, const uint8_t *data, size_t len);
int32_t zb_store_take(uint64_t store, uint32_t outbox, uint64_t reply);
void zb_store_fence(uint64_t store);
int32_t zb_store_heads(uint64_t view, uint64_t reply);
int32_t zb_store_prefetch(uint64_t view);
int32_t zb_id(uint64_t view, uint64_t reply);
int32_t zb_net(uint64_t view, const uint8_t *action, size_t action_len, const uint8_t *input, size_t input_len, uint64_t reply);

#endif
