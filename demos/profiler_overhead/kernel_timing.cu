// Per-kernel timing benchmark for observer-effect analysis.
//
// Usage:
//   ./kt <fma|mem|empty|conc_fma|conc_mem|conc_empty> <launches> <iters> <blocks> <threads> [buf_mb] [reps]
//
// - launches: number of measured launches per stream (5 warmup launches per stream precede them)
// - iters:    FMA chain iterations (fma modes)
// - buf_mb:   buffer size in MiB (mem modes, default 64)
// - reps:     passes over the buffer inside one kernel (mem modes, default 1)
//
// Prints per-kernel CUDA-event durations and summary stats. In ncu runs the
// event-based numbers may be distorted by replay; use ncu's own Duration for
// the profiled numbers. Baseline runs use these event numbers.

#include <cuda_runtime.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

__global__ void fma_kernel(float *out, int iters) {
    float x = 1.0f + (float)(threadIdx.x + blockIdx.x * blockDim.x) * 1e-7f;
#pragma unroll 1
    for (int i = 0; i < iters; ++i) x = fmaf(x, 1.000000119f, 1e-9f);
    out[blockIdx.x * blockDim.x + threadIdx.x] = x;
}

__global__ void mem_kernel(const float *__restrict__ in, float *out, long n, int reps) {
    float acc = 0.0f;
    const long stride = (long)gridDim.x * blockDim.x;
    const long tid = (long)blockIdx.x * blockDim.x + threadIdx.x;
    for (int r = 0; r < reps; ++r) {
        for (long i = tid; i < n; i += stride) acc += __ldg(in + i);
    }
    if (acc == 12345.678f) out[0] = acc;  // never true; keeps the loads alive
}

__global__ void empty_kernel(float *out) {
    if (blockIdx.x == 0xffffffffu) out[0] = 1.0f;
}

static void check(cudaError_t e, const char *what) {
    if (e != cudaSuccess) {
        fprintf(stderr, "CUDA error at %s: %s\n", what, cudaGetErrorString(e));
        exit(1);
    }
}

static void stats(const char *name, std::vector<double> v) {
    if (v.empty()) return;
    std::sort(v.begin(), v.end());
    double sum = 0.0;
    for (double x : v) sum += x;
    double mean = sum / v.size();
    double var = 0.0;
    for (double x : v) var += (x - mean) * (x - mean);
    double sd = std::sqrt(var / v.size());
    double med = (v.size() % 2) ? v[v.size() / 2]
                                : 0.5 * (v[v.size() / 2 - 1] + v[v.size() / 2]);
    size_t p95i = (size_t)(0.95 * (v.size() - 1));
    printf("STAT,%s,%zu,%.3f,%.3f,%.3f,%.3f,%.3f\n", name, v.size(), v.front(), med, mean, sd, v[p95i]);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "usage: %s <mode> <launches> <iters> <blocks> <threads> [buf_mb] [reps]\n", argv[0]);
        return 2;
    }
    const char *mode = argv[1];
    int launches = atoi(argv[2]);
    int iters = atoi(argv[3]);
    int blocks = atoi(argv[4]);
    int threads = atoi(argv[5]);
    int buf_mb = (argc > 6) ? atoi(argv[6]) : 64;
    int reps = (argc > 7) ? atoi(argv[7]) : 1;

    bool conc = (strncmp(mode, "conc", 4) == 0);
    bool mem = (strstr(mode, "mem") != nullptr);
    bool empty = (strstr(mode, "empty") != nullptr);

    cudaDeviceProp prop;
    check(cudaGetDeviceProperties(&prop, 0), "props");
    check(cudaSetDevice(0), "set");

    long n = (long)buf_mb * 1024 * 1024 / (long)sizeof(float);
    size_t out_elems = (size_t)blocks * threads;
    float *d_out0 = nullptr, *d_out1 = nullptr;
    float *d_in0 = nullptr, *d_in1 = nullptr;
    if (mem) {
        check(cudaMalloc(&d_in0, (size_t)n * sizeof(float)), "in0");
        check(cudaMemset(d_in0, 0, (size_t)n * sizeof(float)), "memset0");
        if (conc) {
            check(cudaMalloc(&d_in1, (size_t)n * sizeof(float)), "in1");
            check(cudaMemset(d_in1, 0, (size_t)n * sizeof(float)), "memset1");
        }
    }
    check(cudaMalloc(&d_out0, 1024 * sizeof(float)), "out0");
    if (conc) check(cudaMalloc(&d_out1, 1024 * sizeof(float)), "out1");

    cudaStream_t s0, s1;
    check(cudaStreamCreate(&s0), "s0");
    check(cudaStreamCreate(&s1), "s1");

    auto launch = [&](cudaStream_t s, float *out, float *in) {
        if (empty) {
            empty_kernel<<<blocks, threads, 0, s>>>(out);
        } else if (mem) {
            mem_kernel<<<blocks, threads, 0, s>>>(in, out, n, reps);
        } else {
            fma_kernel<<<blocks, threads, 0, s>>>(out, iters);
        }
    };
    (void)out_elems;

    for (int i = 0; i < 5; ++i) {
        launch(s0, d_out0, d_in0);
        if (conc) launch(s1, d_out1, conc ? d_in1 : d_in0);
    }
    check(cudaDeviceSynchronize(), "warmup");

    std::vector<cudaEvent_t> a0(launches), b0(launches), a1(launches), b1(launches);
    for (int i = 0; i < launches; ++i) {
        check(cudaEventCreate(&a0[i]), "e");
        check(cudaEventCreate(&b0[i]), "e");
        if (conc) {
            check(cudaEventCreate(&a1[i]), "e");
            check(cudaEventCreate(&b1[i]), "e");
        }
    }

    auto host0 = std::chrono::steady_clock::now();
    for (int i = 0; i < launches; ++i) {
        check(cudaEventRecord(a0[i], s0), "rec");
        launch(s0, d_out0, d_in0);
        check(cudaEventRecord(b0[i], s0), "rec");
        if (conc) {
            check(cudaEventRecord(a1[i], s1), "rec");
            launch(s1, d_out1, d_in1);
            check(cudaEventRecord(b1[i], s1), "rec");
        }
    }
    check(cudaStreamSynchronize(s0), "sync0");
    if (conc) check(cudaStreamSynchronize(s1), "sync1");
    auto host1 = std::chrono::steady_clock::now();

    double wall_ms = std::chrono::duration<double, std::milli>(host1 - host0).count();
    std::vector<double> v0, v1;
    for (int i = 0; i < launches; ++i) {
        float ms;
        check(cudaEventElapsedTime(&ms, a0[i], b0[i]), "elapsed");
        v0.push_back(ms * 1000.0);
        if (conc) {
            check(cudaEventElapsedTime(&ms, a1[i], b1[i]), "elapsed");
            v1.push_back(ms * 1000.0);
        }
    }

    printf("DEVICE=%s\nMODE=%s\nLAUNCHES=%d\nITERS=%d\nBLOCKS=%d\nTHREADS=%d\nBUF_MB=%d\nREPS=%d\nWALL_MS=%.3f\n",
           prop.name, mode, launches, iters, blocks, threads, buf_mb, reps, wall_ms);
    for (int i = 0; i < launches; ++i) {
        printf("KERNEL,0,%d,%.3f\n", i, v0[i]);
        if (conc) printf("KERNEL,1,%d,%.3f\n", i, v1[i]);
    }
    stats("0", v0);
    if (conc) stats("1", v1);
    std::vector<double> all = v0;
    all.insert(all.end(), v1.begin(), v1.end());
    stats("all", all);

    for (int i = 0; i < launches; ++i) {
        cudaEventDestroy(a0[i]); cudaEventDestroy(b0[i]);
        if (conc) { cudaEventDestroy(a1[i]); cudaEventDestroy(b1[i]); }
    }
    cudaStreamDestroy(s0); cudaStreamDestroy(s1);
    cudaFree(d_out0); if (conc) cudaFree(d_out1);
    if (mem) { cudaFree(d_in0); if (conc) cudaFree(d_in1); }
    return 0;
}
