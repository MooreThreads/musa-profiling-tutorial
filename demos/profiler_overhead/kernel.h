#pragma once

// MUSA 设备端算子。由调用方先包含 <musa_runtime.h>；本头文件不分配显存，不启动 kernel。
// 张量均为连续行主序 FP32，shape 参数取正整数。除非注明，输入和输出不得重叠。
// 归约要求一维 block，线程数为 2 的幂，且所有线程都参与。

template <bool Max>
static __device__ __forceinline__ float reduce(float value, float* scratch) {
  const int tid = threadIdx.x;
  scratch[tid] = value;
  __syncthreads();
  for (int stride = blockDim.x / 2; stride > 0; stride /= 2) {
    if (tid < stride) {
      const float other = scratch[tid + stride];
      scratch[tid] = Max ? fmaxf(scratch[tid], other) : scratch[tid] + other;
    }
    __syncthreads();
  }
  const float result = scratch[0];
  __syncthreads();  // 所有线程读完后，调用方才能复用 scratch。
  return result;
}

// GEMM：C[m,n] = A[m,k] * B[k,n]，B 不转置。m、n、k 不需要是 kTile 的倍数。
// grid = dim3(ceil(n/kTile), ceil(m/kTile))，block = dim3(kTile, kTile)。
template <int kTile = 16>
static __global__ void gemm(const float* a, const float* b, float* c, int m, int n, int k) {
  static_assert(kTile > 0, "tile size must be positive");
  __shared__ float tile_a[kTile][kTile];
  __shared__ float tile_b[kTile][kTile];
  const int x = threadIdx.x, y = threadIdx.y;
  const int row = blockIdx.y * kTile + y, col = blockIdx.x * kTile + x;
  float acc = 0.0f;
  for (int tile = 0; tile < k / kTile + (k % kTile != 0); ++tile) {
    const int ax = tile * kTile + x, by = tile * kTile + y;
    tile_a[y][x] = row < m && ax < k ? a[static_cast<size_t>(row) * k + ax] : 0.0f;
    tile_b[y][x] = by < k && col < n ? b[static_cast<size_t>(by) * n + col] : 0.0f;
    __syncthreads();
#pragma unroll
    for (int j = 0; j < kTile; ++j) acc = fmaf(tile_a[y][j], tile_b[j][x], acc);
    __syncthreads();
  }
  if (row < m && col < n) c[static_cast<size_t>(row) * n + col] = acc;
}

// 缩放点积注意力：O = softmax(Q*K^T / sqrt(D)) * V。输入为有限值，不加 dropout。
// Q/O: [batch, num_heads, q_len, D]；K/V: [batch, num_heads, k_len, D]。
// grid = batch * num_heads * q_len，block = kThreads，动态共享内存 = k_len * sizeof(float)。
// D 取 16/32/64；头数及序列长度由调用方决定，k_len=4096 时每个 block 需 16 KiB 动态共享内存。
// causal=false 看全部 key；true 时 Q 与 K 右端对齐（解码缓存语义），没有可见 key 的行输出 0。
template <int D, int kThreads = 128>
__global__ void attention(const float* q, const float* k, const float* v, float* out,
                          int q_len, int k_len, bool causal) {
  static_assert(kThreads > 0 && (kThreads & (kThreads - 1)) == 0 && kThreads >= D,
                "block size must be a power of two and at least the head dimension");
  static_assert(D == 16 || D == 32 || D == 64, "unsupported head dimension");
  extern __shared__ float scores[];
  __shared__ float query[D];
  __shared__ float scratch[kThreads];
  const int tid = threadIdx.x;
  const size_t row = blockIdx.x;
  const size_t kv_base = (row / q_len) * k_len * D;
  const int qi = static_cast<int>(row % q_len);
  const int visible = causal ? k_len - q_len + qi + 1 : k_len;
  if (visible <= 0) {
    if (tid < D) out[row * D + tid] = 0.0f;
    return;
  }
  if (tid < D) query[tid] = q[row * D + tid];
  __syncthreads();

  const float scale = rsqrtf(static_cast<float>(D));
  float local_max = -__builtin_inff();
  for (int j = tid; j < visible; j += kThreads) {
    const float* key = k + kv_base + static_cast<size_t>(j) * D;
    float dot = 0.0f;
#pragma unroll
    for (int d = 0; d < D; ++d) dot = fmaf(query[d], key[d], dot);
    scores[j] = dot * scale;
    local_max = fmaxf(local_max, scores[j]);
  }
  const float row_max = reduce<true>(local_max, scratch);
  float local_sum = 0.0f;
  for (int j = tid; j < visible; j += kThreads) {
    scores[j] = expf(scores[j] - row_max);
    local_sum += scores[j];
  }
  // 先归一化权重，避免对大幅值 V 求平均时，未归一化的和先溢出。
  const float inv_denom = 1.0f / reduce<false>(local_sum, scratch);
  if (tid < D) {
    float weighted = 0.0f;
    for (int j = 0; j < visible; ++j) {
      weighted = fmaf(scores[j] * inv_denom, v[kv_base + static_cast<size_t>(j) * D + tid], weighted);
    }
    out[row * D + tid] = weighted;
  }
}

// ReLU：y = max(x, 0)，允许原地计算；NaN 原样传播。使用任意一维 grid/block。
static __global__ void relu(const float* x, float* y, size_t count) {
  const size_t step = static_cast<size_t>(gridDim.x) * blockDim.x;
  for (size_t i = static_cast<size_t>(blockIdx.x) * blockDim.x + threadIdx.x;
       i < count; i += step) {
    const float value = x[i];
    y[i] = value <= 0.0f ? 0.0f : value;
  }
}

// LayerNorm：按最后一维 width 做总体方差归一化，再逐列乘 gamma、加 beta。
// x/y: [rows, width]，允许 x == y。gamma/beta: [width]，可分别传 nullptr 表示 1/0。
// grid = rows，block = kThreads；eps > 0，常用 1e-5f。
template <int kThreads = 128>
static __global__ void layernorm(const float* x, const float* gamma, const float* beta,
                                 float* y, int width, float eps) {
  static_assert(kThreads > 0 && (kThreads & (kThreads - 1)) == 0, "block size must be a power of two");
  __shared__ float scratch[kThreads];
  const size_t base = static_cast<size_t>(blockIdx.x) * width;
  const int tid = threadIdx.x;
  float sum = 0.0f;
  for (int j = tid; j < width; j += kThreads) sum += x[base + j];
  const float mean = reduce<false>(sum, scratch) / width;

  // 先减均值再算平方，避免用 E[x²] - E[x]² 时相近的两个量相减。
  float squared = 0.0f;
  for (int j = tid; j < width; j += kThreads) {
    const float diff = x[base + j] - mean;
    squared = fmaf(diff, diff, squared);
  }
  const float inv_std = rsqrtf(reduce<false>(squared, scratch) / width + eps);
  for (int j = tid; j < width; j += kThreads) {
    const float norm = (x[base + j] - mean) * inv_std;
    y[base + j] = fmaf(norm, gamma ? gamma[j] : 1.0f, beta ? beta[j] : 0.0f);
  }
}

struct Candidate {
  float value;
  int index;  // -1 表示没有候选项。
};

// 按值降序；NaN 排在数值之后。值相等或均为 NaN 时，原始下标小的优先。
static __device__ __forceinline__ bool precedes(Candidate a, Candidate b) {
  if (a.index < 0 || b.index < 0) return a.index >= 0 && b.index < 0;
  const bool a_nan = isnan(a.value), b_nan = isnan(b.value);
  if (a_nan != b_nan) return !a_nan;
  if (!a_nan && a.value != b.value) return a.value > b.value;
  return a.index < b.index;
}

static __device__ __forceinline__ Candidate next_candidate(const float* row, int width,
                                                            Candidate previous) {
  Candidate best{0.0f, -1};
  for (int j = threadIdx.x; j < width; j += blockDim.x) {
    const Candidate item{row[j], j};
    if ((previous.index < 0 || precedes(previous, item)) && precedes(item, best)) best = item;
  }
  return best;
}

// TopK：对 x[rows, width] 的每行取最大的 k 个值和对应的行内下标，按值降序输出。
// values/indices: [rows, k]，1 <= k <= width；grid = rows，block = kThreads。
template <int kThreads = 128>
static __global__ void topk(const float* x, float* values, int* indices, int width, int k) {
  static_assert(kThreads > 0 && (kThreads & (kThreads - 1)) == 0, "block size must be a power of two");
  __shared__ Candidate candidates[kThreads];
  const int tid = threadIdx.x;
  const size_t row = blockIdx.x;
  const float* input = x + row * width;
  Candidate local = next_candidate(input, width, {0.0f, -1});
  for (int rank = 0; rank < k; ++rank) {
    candidates[tid] = local;
    __syncthreads();
    for (int stride = kThreads / 2; stride > 0; stride /= 2) {
      if (tid < stride && precedes(candidates[tid + stride], candidates[tid])) {
        candidates[tid] = candidates[tid + stride];
      }
      __syncthreads();
    }
    const Candidate winner = candidates[0];
    __syncthreads();
    if (tid == 0) {
      values[row * k + rank] = winner.value;
      indices[row * k + rank] = winner.index;
    }
    // 只有获胜线程需要更新自己的候选项，其余线程沿用上轮结果。
    if (rank + 1 < k && local.index == winner.index) {
      local = next_candidate(input, width, winner);
    }
  }
}
