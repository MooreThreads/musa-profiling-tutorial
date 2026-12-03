// 固定 fma、1 条 stream。replay 由 ncu 命令选择。
// nvcc -O3 -std=c++17 -arch=sm_86 bench_fma_1.cu -o bench_fma_1
#include <musa_runtime.h>

#include <chrono>
#include <cstdio>

constexpr int kWarmup = 5;
constexpr int kLaunches = 20;
constexpr int kThreads = 1;
constexpr int kIters = 100;

#define CUDA_CHECK(call)                                                             \
  do {                                                                         \
    musaError_t status = (call);                                               \
    if (status != musaSuccess) {                                               \
      std::fprintf(stderr, "%s: %s\n", #call, musaGetErrorString(status));    \
      return 1;                                                                \
    }                                                                          \
  } while (0)

__global__ void fma_kernel(float* out, int iters) {
  float x = 1.0f + static_cast<float>(threadIdx.x + blockIdx.x * blockDim.x) * 1e-7f;
#pragma unroll 1
  for (int i = 0; i < iters; ++i) x = fmaf(x, 1.000000119f, 1e-9f);
  out[static_cast<size_t>(blockIdx.x) * blockDim.x + threadIdx.x] = x;
}

int main() {
  CUDA_CHECK(musaSetDevice(0));
  musaDeviceProp prop{};
  CUDA_CHECK(musaGetDeviceProperties(&prop, 0));
  const int blocks = 1;

  float* out = nullptr;
  CUDA_CHECK(musaMalloc(&out, static_cast<size_t>(blocks) * kThreads * sizeof(float)));
  musaStream_t stream;
  CUDA_CHECK(musaStreamCreate(&stream));
  for (int i = 0; i < kWarmup; ++i) {
    fma_kernel<<<blocks, kThreads, 0, stream>>>(out, kIters);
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
    fma_kernel<<<blocks, kThreads, 0, stream>>>(out, kIters);
    CUDA_CHECK(musaGetLastError());
    CUDA_CHECK(musaEventRecord(stop[i], stream));
  }
  CUDA_CHECK(musaStreamSynchronize(stream));
  const double wall_us = std::chrono::duration<double, std::micro>(
                             std::chrono::steady_clock::now() - begin)
                             .count();

  std::printf("DEVICE=%s\nWORKLOAD=fma\nSTREAMS=1\nBLOCKS=%d\nTHREADS=%d\nITERS=%d\nWALL_US=%.3f\n",
              prop.name, blocks, kThreads, kIters, wall_us);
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
