// JNI entry points used by the Kotlin camera / USB code. Dart owns the fc_rx
// handle (created through FFI) and hands its address to Kotlin.
#include <jni.h>

#include "flashcom.h"

extern "C" {

JNIEXPORT jint JNICALL Java_com_flashcom_flashcom_NativeBridge_processFrame(
    JNIEnv* env, jclass, jlong rx, jobject buffer, jint width, jint height, jint stride, jlong ts) {
  if (!rx || !buffer) return -1;
  auto* y = static_cast<const uint8_t*>(env->GetDirectBufferAddress(buffer));
  if (!y) return -1;
  jlong cap = env->GetDirectBufferCapacity(buffer);
  if (cap < (jlong)stride * (height - 1) + width) return -1;
  return fc_rx_process_frame(reinterpret_cast<fc_rx*>(rx), y, width, height, stride, ts);
}

JNIEXPORT jint JNICALL Java_com_flashcom_flashcom_NativeBridge_pushRuns(
    JNIEnv* env, jclass, jlong rx, jint channel, jintArray runs, jlong ts) {
  if (!rx || !runs) return -1;
  jsize n = env->GetArrayLength(runs);
  jint* p = env->GetIntArrayElements(runs, nullptr);
  int r = fc_rx_push_runs(reinterpret_cast<fc_rx*>(rx), channel, reinterpret_cast<const int32_t*>(p), n, ts);
  env->ReleaseIntArrayElements(runs, p, JNI_ABORT);
  return r;
}

JNIEXPORT jint JNICALL Java_com_flashcom_flashcom_NativeBridge_version(JNIEnv*, jclass) {
  return fc_version();
}

}  // extern "C"
