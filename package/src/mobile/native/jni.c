#include <jni.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "mobile.h"

// Pass UTF-8 byte arrays so supplementary characters survive the Java bridge.
JNIEXPORT jbyteArray JNICALL
Java_dev_electrobun_mobile_MainActivity_dispatch(JNIEnv *env, jclass activity, jbyteArray data) {
    (void)activity;
    if (!data) return NULL;
    jsize size = (*env)->GetArrayLength(env, data);
    char *message = malloc((size_t)size + 1);
    if (!message) return NULL;
    (*env)->GetByteArrayRegion(env, data, 0, size, (jbyte *)message);
    if ((*env)->ExceptionCheck(env) || memchr(message, 0, size)) {
        free(message);
        return NULL;
    }
    message[size] = 0;
    const char *reply = electrobun_mobile_dispatch(message);
    free(message);
    if (!reply) return NULL;
    size_t len = strlen(reply);
    if (len > INT32_MAX) return NULL;
    jbyteArray result = (*env)->NewByteArray(env, (jsize)len);
    if (result) (*env)->SetByteArrayRegion(env, result, 0, (jsize)len, (const jbyte *)reply);
    return result;
}
