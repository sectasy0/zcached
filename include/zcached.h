#ifndef ZCACHED_H
#define ZCACHED_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZCACHED_ABI_VERSION 1

typedef enum zcached_result {
    ZCACHED_RESULT_OK = 0,
    ZCACHED_RESULT_NOT_FOUND = 1,
    ZCACHED_RESULT_INVALID_ARGUMENT = 2,
    ZCACHED_RESULT_INVALID_RESPONSE = 3,
    ZCACHED_RESULT_SERVER_ERROR = 4,
    ZCACHED_RESULT_CONNECTION_CLOSED = 5,
    ZCACHED_RESULT_TIMEOUT = 6,
    ZCACHED_RESULT_IO_ERROR = 7,
    ZCACHED_RESULT_TLS_ERROR = 8,
    ZCACHED_RESULT_OUT_OF_MEMORY = 9,
    /* The client belongs to another thread; nothing was sent. */
    ZCACHED_RESULT_WRONG_THREAD = 10
} zcached_result;

typedef enum zcached_command {
    ZCACHED_COMMAND_PING = 0,
    ZCACHED_COMMAND_AUTH = 1,
    ZCACHED_COMMAND_GET = 2,
    ZCACHED_COMMAND_SET = 3,
    ZCACHED_COMMAND_GSET = 4,
    ZCACHED_COMMAND_EXPIRE = 5,
    ZCACHED_COMMAND_TTL = 6,
    ZCACHED_COMMAND_PERSIST = 7,
    ZCACHED_COMMAND_DELETE = 8,
    ZCACHED_COMMAND_FLUSH = 9,
    ZCACHED_COMMAND_MGET = 10,
    ZCACHED_COMMAND_MSET = 11,
    ZCACHED_COMMAND_MSETNX = 12,
    ZCACHED_COMMAND_INCR = 13,
    ZCACHED_COMMAND_DECR = 14,
    ZCACHED_COMMAND_APPEND = 15,
    ZCACHED_COMMAND_DBSIZE = 16,
    ZCACHED_COMMAND_SAVE = 17,
    ZCACHED_COMMAND_ASAVE = 18,
    ZCACHED_COMMAND_KEYS = 19,
    ZCACHED_COMMAND_LASTSAVE = 20,
    ZCACHED_COMMAND_SIZEOF = 21,
    ZCACHED_COMMAND_RENAME = 22,
    ZCACHED_COMMAND_ECHO = 23,
    ZCACHED_COMMAND_COPY = 24,
    ZCACHED_COMMAND_INFO = 25,
    ZCACHED_COMMAND_COMMAND = 26,
    ZCACHED_COMMAND_CLIENT = 27,
    ZCACHED_COMMAND_GETEX = 28
} zcached_command;

typedef enum zcached_getex_mode {
    ZCACHED_GETEX_NONE = 0,
    ZCACHED_GETEX_PERSIST = 1,
    ZCACHED_GETEX_EX = 2,
    ZCACHED_GETEX_PX = 3,
    ZCACHED_GETEX_EXAT = 4,
    ZCACHED_GETEX_PXAT = 5
} zcached_getex_mode;

typedef enum zcached_type {
    ZCACHED_VALUE_STRING = 0,
    ZCACHED_VALUE_INTEGER = 1,
    ZCACHED_VALUE_FLOAT = 2,
    ZCACHED_VALUE_MAP = 3,
    ZCACHED_VALUE_BOOLEAN = 4,
    ZCACHED_VALUE_ARRAY = 5,
    ZCACHED_VALUE_SET = 6,
    ZCACHED_VALUE_UNORDERED_SET = 7,
    ZCACHED_VALUE_NULL = 8
} zcached_type;

typedef enum zcached_tls_verify_mode {
    ZCACHED_TLS_VERIFY_NONE = 0,
    ZCACHED_TLS_VERIFY_CA = 1,
    ZCACHED_TLS_VERIFY_CA_AND_HOST = 2
} zcached_tls_verify_mode;

typedef struct zcached_client zcached_client;
typedef struct zcached_value zcached_value;
typedef struct zcached_pipeline zcached_pipeline;

typedef struct zcached_options {
    size_t struct_size;
    uint32_t abi_version;
    const char *host;
    uint16_t port;
    const char *token;
    uint32_t connect_timeout_ms;
    uint32_t read_timeout_ms;
    uint32_t write_timeout_ms;
    size_t max_response_bytes;
    size_t read_chunk_bytes;
    uint8_t reconnect_attempts;
    uint32_t reconnect_initial_delay_ms;
    uint32_t reconnect_max_delay_ms;
    bool tls_enabled;
    zcached_tls_verify_mode tls_verify_mode;
    const char *tls_server_name;
    const char *tls_ca_path;
    const char *tls_cert_path;
    const char *tls_key_path;
} zcached_options;

typedef struct zcached_request {
    zcached_command command;
    const zcached_value *const *arguments;
    size_t argument_count;
} zcached_request;

typedef struct zcached_key_value {
    const char *key;
    const zcached_value *value;
} zcached_key_value;

uint32_t zcached_client_abi_version(void);
void zcached_options_init(zcached_options *options);

/*
 * Threads: a client belongs to the thread that called zcached_connect. On any
 * other thread, functions that take the client, zcached_pipeline_add and
 * zcached_pipeline_execute return ZCACHED_RESULT_WRONG_THREAD without touching
 * the connection, and zcached_pipeline_create returns NULL. A lock does not
 * change this: use one client per thread.
 *
 * zcached_close may be called on any thread, once no other call on the client
 * is running or can start. Values, pipeline results and zcached_pipeline_free
 * are not tied to a thread, but must not be used by two threads at once.
 *
 * The library does not install signal handlers and does not raise SIGPIPE.
 */
zcached_client *zcached_connect(const zcached_options *options);
void zcached_close(zcached_client *client);
/* Text of the client's last error; "WrongThread" on a thread that does not own it. */
const char *zcached_last_error(const zcached_client *client);

zcached_result zcached_execute(
    zcached_client *client,
    zcached_command command,
    const zcached_value *const *arguments,
    size_t argument_count,
    zcached_value **output);
zcached_result zcached_ping(zcached_client *client);
zcached_result zcached_auth(zcached_client *client, const char *token);
zcached_result zcached_auth_reload(zcached_client *client);
zcached_result zcached_info(zcached_client *client, zcached_value **output);
zcached_result zcached_commands(zcached_client *client, zcached_value **output);
zcached_result zcached_command_count(zcached_client *client,
                                     zcached_value **output);
zcached_result zcached_client_list(zcached_client *client,
                                   zcached_value **output);
zcached_result zcached_client_id(zcached_client *client,
                                 zcached_value **output);
zcached_result zcached_get(zcached_client *client, const char *key,
                           zcached_value **output);
zcached_result zcached_getex(zcached_client *client, const char *key,
                             zcached_getex_mode mode, int64_t expiry,
                             zcached_value **output);
zcached_result zcached_set(zcached_client *client, const char *key,
                           const zcached_value *value);
zcached_result zcached_set_ex(zcached_client *client, const char *key,
                              const zcached_value *value, int64_t seconds);
zcached_result zcached_set_px(zcached_client *client, const char *key,
                              const zcached_value *value, int64_t milliseconds);
zcached_result zcached_gset(zcached_client *client, const char *key,
                            const zcached_value *value,
                            zcached_value **output);
zcached_result zcached_expire(zcached_client *client, const char *key,
                              int64_t seconds, zcached_value **output);
zcached_result zcached_ttl(zcached_client *client, const char *key,
                           zcached_value **output);
zcached_result zcached_persist(zcached_client *client, const char *key,
                               zcached_value **output);
zcached_result zcached_delete(zcached_client *client, const char *key);
zcached_result zcached_flush(zcached_client *client);
zcached_result zcached_mget(zcached_client *client, const char *const *keys,
                            size_t count, zcached_value **output);
zcached_result zcached_mset(zcached_client *client,
                            const zcached_key_value *pairs, size_t count);
zcached_result zcached_msetnx(zcached_client *client,
                              const zcached_key_value *pairs, size_t count,
                              zcached_value **output);
zcached_result zcached_incr(zcached_client *client, const char *key,
                            zcached_value **output);
zcached_result zcached_decr(zcached_client *client, const char *key,
                            zcached_value **output);
zcached_result zcached_append(zcached_client *client, const char *key,
                              const char *value, zcached_value **output);
zcached_result zcached_dbsize(zcached_client *client, zcached_value **output);
zcached_result zcached_save(zcached_client *client);
zcached_result zcached_asave(zcached_client *client);
zcached_result zcached_keys(zcached_client *client, zcached_value **output);
zcached_result zcached_lastsave(zcached_client *client,
                                zcached_value **output);
zcached_result zcached_sizeof(zcached_client *client, const char *key,
                              zcached_value **output);
zcached_result zcached_rename(zcached_client *client, const char *source,
                              const char *destination);
zcached_result zcached_echo(zcached_client *client, const char *message,
                            zcached_value **output);
zcached_result zcached_copy(zcached_client *client, const char *source,
                            const char *destination, bool replace);

zcached_value *zcached_value_new_string(const void *data, size_t length);
zcached_value *zcached_value_new_integer(int64_t value);
zcached_value *zcached_value_new_float(double value);
zcached_value *zcached_value_new_boolean(bool value);
zcached_value *zcached_value_new_null(void);
zcached_value *zcached_value_new_array(
    const zcached_value *const *items, size_t count);
zcached_value *zcached_value_new_map(
    const void *const *keys, const size_t *key_lengths,
    const zcached_value *const *values, size_t count);
zcached_value *zcached_value_new_set(
    const zcached_value *const *items, size_t count);
zcached_value *zcached_value_new_unordered_set(
    const zcached_value *const *items, size_t count);
void zcached_value_free(zcached_value *value);

zcached_type zcached_value_type(const zcached_value *value);
bool zcached_value_as_string(const zcached_value *value,
                             const void **output, size_t *length);
bool zcached_value_as_integer(const zcached_value *value, int64_t *output);
bool zcached_value_as_float(const zcached_value *value, double *output);
bool zcached_value_as_boolean(const zcached_value *value, bool *output);
size_t zcached_value_length(const zcached_value *value);
bool zcached_value_array_at(const zcached_value *value, size_t index,
                            zcached_value **output);
bool zcached_value_map_at(const zcached_value *value, size_t index,
                          const void **key_output, size_t *key_length_output,
                          zcached_value **value_output);
bool zcached_value_set_at(const zcached_value *value, size_t index,
                          zcached_value **output);

/*
 * A pipeline refers to its client. After zcached_close, only its results may be
 * read and zcached_pipeline_free called; zcached_pipeline_add and
 * zcached_pipeline_execute would use freed memory.
 */
zcached_pipeline *zcached_pipeline_create(zcached_client *client);
zcached_result zcached_pipeline_add(zcached_pipeline *pipeline,
                                    const zcached_request *request);
zcached_result zcached_pipeline_execute(zcached_pipeline *pipeline);
size_t zcached_pipeline_result_count(const zcached_pipeline *pipeline);
zcached_result zcached_pipeline_result(
    const zcached_pipeline *pipeline, size_t index,
    const zcached_value **output);
void zcached_pipeline_free(zcached_pipeline *pipeline);

#ifdef __cplusplus
}
#endif

#endif
