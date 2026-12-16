// CI-only link stub (Spec 019 G42); see SherpaOnnxC.h. No recognizer, stream or result is ever created.
#include "SherpaOnnxC.h"

#include <stddef.h>

const SherpaOnnxOfflineRecognizer *SherpaOnnxCreateOfflineRecognizer(const SherpaOnnxOfflineRecognizerConfig *config) {
  (void)config;
  return NULL;
}
void SherpaOnnxDestroyOfflineRecognizer(const SherpaOnnxOfflineRecognizer *recognizer) { (void)recognizer; }
const SherpaOnnxOfflineStream *SherpaOnnxCreateOfflineStream(const SherpaOnnxOfflineRecognizer *recognizer) {
  (void)recognizer;
  return NULL;
}
void SherpaOnnxDestroyOfflineStream(const SherpaOnnxOfflineStream *stream) { (void)stream; }
void SherpaOnnxAcceptWaveformOffline(const SherpaOnnxOfflineStream *stream, int32_t sample_rate, const float *samples,
                                     int32_t n) {
  (void)stream, (void)sample_rate, (void)samples, (void)n;
}
void SherpaOnnxDecodeOfflineStream(const SherpaOnnxOfflineRecognizer *recognizer, const SherpaOnnxOfflineStream *stream) {
  (void)recognizer, (void)stream;
}
const SherpaOnnxOfflineRecognizerResult *SherpaOnnxGetOfflineStreamResult(const SherpaOnnxOfflineStream *stream) {
  (void)stream;
  return NULL;
}
void SherpaOnnxDestroyOfflineRecognizerResult(const SherpaOnnxOfflineRecognizerResult *result) { (void)result; }
