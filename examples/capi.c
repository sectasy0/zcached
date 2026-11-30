#include <stdio.h>
#include <string.h>
#include <zcached.h>

int main(void) {
    zcached_options options;
    zcached_options_init(&options);
    options.host = "127.0.0.1";
    options.port = 7556;

    zcached_client *client = zcached_connect(&options);
    if (client == NULL) {
        fputs("failed to connect\n", stderr);
        return 1;
    }

    zcached_value *input = zcached_value_new_string("hello", 5);
    if (input == NULL || zcached_set(client, "example:key", input) != ZCACHED_RESULT_OK) {
        zcached_value_free(input);
        zcached_close(client);
        return 1;
    }
    zcached_value_free(input);

    zcached_value *output = NULL;
    if (zcached_get(client, "example:key", &output) != ZCACHED_RESULT_OK) {
        fprintf(stderr, "%s\n", zcached_last_error(client));
        zcached_close(client);
        return 1;
    }

    const void *bytes = NULL;
    size_t length = 0;
    if (!zcached_value_as_string(output, &bytes, &length)) {
        zcached_value_free(output);
        zcached_close(client);
        return 1;
    }

    printf("%.*s\n", (int)length, (const char *)bytes);
    zcached_value_free(output);
    zcached_close(client);
    return 0;
}
