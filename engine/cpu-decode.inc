// Included in ggml_compute_forward_mul_mat_id after the activation rows have
// been quantized. Use the backend's dot products and scale handling unchanged.
// One token has at most k products. There is no reason to initialize and scan
// an expert-sized sparse matrix, or to balance each product independently.
if (ids->ne[1] == 1 && n_ids > 0 && n_as >= 16 && ne01 >= 64 &&
        dst->type == GGML_TYPE_F32 && ne01 <= INT_MAX / n_ids) {
    atomic_int * next_tile = (atomic_int *) atomic_current_chunk;
    if (ith == 0) {
        *next_tile = nth;
    }
    ggml_barrier(params->threadpool);

    const size_t stride = src1->type == vec_dot_type ? nb11 : ggml_row_size(vec_dot_type, ne10);
    const char * activations = (const char *) (src1->type == vec_dot_type ? src1->data : params->wdata);
    const ggml_vec_dot_t dot = type_traits_cpu[type].vec_dot;
    const int rows_per_tile = 64;
    const int tiles = (int) ((ne01 + rows_per_tile - 1) / rows_per_tile);
    for (int work = ith; work < tiles * n_ids;
            work = atomic_fetch_add_explicit(next_tile, 1, memory_order_relaxed)) {
        const int rank = work / tiles;
        const int expert = *(const int32_t *) ((const char *) ids->data + rank * ids->nb[0]);
        GGML_ASSERT(expert >= -1 && expert < n_as);
        const int64_t first = (work % tiles) * rows_per_tile;
        const int64_t end = MIN(first + rows_per_tile, ne01);
        float * out = (float *) ((char *) dst->data + rank * nb1);
        // A CPU/GPU split uses -1 for ranks evaluated by the other backend.
        if (expert < 0) {
            memset(out + first, 0, (end - first) * sizeof(float));
            continue;
        }
        const char * weights = (const char *) src0->data + expert * nb02;
        const char * x = activations + (rank % ne11) * stride;
        for (int64_t r = first; r < end; ++r) {
            dot(ne00, out + r, 0, weights + r * nb01, 0, x, 0, 1);
        }
    }
    ggml_compute_forward_mul_mat_id_scale(params, dst);
    return;
}

// Small-batch MoE decode (e.g. DFlash / speculative verification with 2..8 tokens):
// compact active experts so threads work-steal across ALL active (expert, tile)
// pairs in one flat queue instead of per-expert loops over all 256 experts,
// reading each weight row once for every token in the batch that selected it.
if (ids->ne[1] >= 2 && ids->ne[1] <= 8 && n_ids > 0 && n_as >= 16 && ne01 >= 64 &&
        dst->type == GGML_TYPE_F32 && ne01 <= INT_MAX / n_as) {
    atomic_int * next_tile = (atomic_int *) atomic_current_chunk[0];
    int32_t * active_meta = (int32_t *) atomic_current_chunk[1];
    int32_t * active_exps = active_meta + 1;

    if (ith == 0) {
        memset(matrix_row_counts, 0, n_as * sizeof(int64_t));
        int32_t n_active = 0;
        for (int64_t iid1 = 0; iid1 < ids->ne[1]; ++iid1) {
            for (int id = 0; id < n_ids; ++id) {
                const int32_t i02 = *(const int32_t *) ((const char *) ids->data + iid1 * ids->nb[1] + id * ids->nb[0]);
                GGML_ASSERT(i02 == -1 || (i02 >= 0 && i02 < n_as));
                if (i02 == -1) {
                    memset((char *) dst->data + id * nb1 + iid1 * nb2, 0, ne0 * nb0);
                    continue;
                }
                if (matrix_row_counts[i02] == 0) {
                    active_exps[n_active++] = i02;
                }
                MMID_MATRIX_ROW(i02, matrix_row_counts[i02]) = (struct mmid_row_mapping) { id, iid1 };
                matrix_row_counts[i02] += 1;
            }
        }
        active_meta[0] = n_active;
        *next_tile = nth;
    }
    ggml_barrier(params->threadpool);

    const int32_t n_active = active_meta[0];
    const size_t row_size = ggml_row_size(vec_dot_type, ne10);
    const char * activations = (const char *) (src1->type == vec_dot_type ? src1->data : params->wdata);
    const bool packed_x = src1_cont || src1->type != vec_dot_type;
    const ggml_vec_dot_t dot = type_traits_cpu[type].vec_dot;
    const int rows_per_tile = 64;
    const int tiles = (int) ((ne01 + rows_per_tile - 1) / rows_per_tile);
    const int total_work = tiles * n_active;

    for (int work = ith; work < total_work;
            work = atomic_fetch_add_explicit(next_tile, 1, memory_order_relaxed)) {
        const int expert = active_exps[work / tiles];
        const int64_t cne1 = matrix_row_counts[expert];
        const int64_t first = (work % tiles) * rows_per_tile;
        const int64_t end = MIN(first + rows_per_tile, ne01);
        const char * weights = (const char *) src0->data + expert * nb02;
        for (int64_t r = first; r < end; ++r) {
            const char * w_row = weights + r * nb01;
            for (int64_t k = 0; k < cne1; ++k) {
                const struct mmid_row_mapping map = MMID_MATRIX_ROW(expert, k);
                const int64_t i11 = map.i1 % ne11;
                const int64_t i12 = map.i2;
                const char * x = activations + (packed_x
                    ? (size_t) (i11 + i12 * ne11) * row_size
                    : (size_t) (i11 * nb11 + i12 * nb12));
                float * out = (float *) ((char *) dst->data + map.i1 * nb1 + map.i2 * nb2);
                dot(ne00, out + r, 0, w_row, 0, x, 0, 1);
            }
        }
    }
    ggml_compute_forward_mul_mat_id_scale(params, dst);
    return;
}
