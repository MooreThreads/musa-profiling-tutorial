// 固定 empty、1 条 stream。replay 由 ncu 命令选择。
// nvcc -O3 -std=c++17 -arch=sm_86 bench_empty_1.cu -o bench_empty_1
#include <musa_runtime.h>

#include <chrono>
#include <cstdio>

constexpr int kWarmup = 5;
constexpr int kLaunches = 20;
constexpr int kThreads = 1;

#define CUDA_CHECK(call)                                                             \
  do {                                                                         \
    musaError_t status = (call);                                               \
    if (status != musaSuccess) {                                               \
      std::fprintf(stderr, "%s: %s\n", #call, musaGetErrorString(status));    \
      return 1;                                                                \
    }                                                                          \
  } while (0)

__global__ void empty_kernel(float* out) {
  if (blockIdx.x == 0xffffffffu) out[0] = 1.0f;
}

int main() {
  CUDA_CHECK(musaSetDevice(0));
  musaDeviceProp prop{};
  CUDA_CHECK(musaGetDeviceProperties(&prop, 0));
  const int blocks = 1;

  float* out = nullptr;
  CUDA_CHECK(musaMalloc(&out, 1024 * sizeof(float)));
  musaStream_t stream;
  CUDA_CHECK(musaStreamCreate(&stream));
  for (int i = 0; i < kWarmup; ++i) {
    empty_kernel<<<blocks, kThreads, 0, stream>>>(out);
    CUDA_CHECK(musaGetLastError());
  }
  CUDA_CHECK(musaStreamSynchronize(stream));

  musaEvent_t start[kLaunches], stop[kLaunches];
  for (int i = 0; i < kLaunches; ++i) {
    CUDA_CHECK(musaEventCreate(&start[i]));
    CUDA_CHECK(musaEventCreate(&stop[i]));
  }
  const auto begin = std::chrono::steady_clock::now();
  for (int i = 0; i < kLaunches; ++i) {
    CUDA_CHECK(musaEventRecord(start[i], stream));
    empty_kernel<<<blocks, kThreads, 0, stream>>>(out);
    CUDA_CHECK(musaGetLastError());
    CUDA_CHECK(musaEventRecord(stop[i], stream));
  }
  CUDA_CHECK(musaStreamSynchronize(stream));
  const double wall_us = std::chrono::duration<double, std::micro>(
                             std::chrono::steady_clock::now() - begin)
                             .count();

  std::printf("DEVICE=%s\nWORKLOAD=empty\nSTREAMS=1\nBLOCKS=%d\nTHREADS=%d\nWALL_US=%.3f\n",
              prop.name, blocks, kThreads, wall_us);
  for (int i = 0; i < kLaunches; ++i) {
    float ms = 0;
    CUDA_CHECK(musaEventElapsedTime(&ms, start[i], stop[i]));
    std::printf("EVENT,%d,0,%.3f\n", i, ms * 1000.0);
    CUDA_CHECK(musaEventDestroy(start[i]));
    CUDA_CHECK(musaEventDestroy(stop[i]));
  }
  CUDA_CHECK(musaStreamDestroy(stream));
  CUDA_CHECK(musaFree(out));
}
