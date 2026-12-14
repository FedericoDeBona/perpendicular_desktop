/* Host-only transport test against two successive Neptune render workers. */
#include <virglrenderer.h>
#include "neptune/npt_transport_defs.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
   context_id = 81, resource_id = 3, ring_id = 11, blob_bytes = 4096,
   head_offset = 0, tail_offset = 4, status_offset = 8, extra_offset = 16,
   buffer_offset = 64, buffer_bytes = 1024, virtqueue_seqno = 93,
   checkpoint_seqno = virtqueue_seqno + 1,
   device_id = 31, immediate_id = 33, texture_id = 37, transfer_id = 5,
   tex_width = 4, tex_height = 3, texel_count = tex_width * tex_height,
   checkpoint_id = 7, graph_id = 9, graph_bytes = 16384,
   view_id = 41, deferred_id = 43, vertex_id = 47, pixel_id = 49,
   sampler_id = 51, sampler_slot = 5, rasterizer_id = 53, video_device_id = 55, video_context_id = 59,
   buffer_id = 57, constant_slot = 3,
   sample_texture_id = 61, shader_view_id = 63, shader_view_slot = 6, input_layout_id = 65,
   sample_buffer_id = 67, buffer_view_id = 69, buffer_view_slot = 7,
   fence_id = 71, fence_offset = 3000, fence_initial = 13, fence_resumed = 29,
   staging_texture_id = 73, hull_id = 75, domain_id = 77, integer_texture_id = 79, mip_target_id = 81,
   reply_offset = 2048, reply_size = 512, control_offset = 3072,
   desc_reply_size = sizeof(struct npt_reply_header) + sizeof(uint64_t) + 11 * sizeof(uint32_t),
};

#define RING_CMD(cmd) NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_RING, NPT_TRANSPORT_RING_ ## cmd)

static int cookie;
static struct virgl_renderer_callbacks callbacks = { .version = 1 };

static void
check(int status, const char *operation)
{
   if (status) {
      fprintf(stderr, "%s: %d\n", operation, status);
      exit(2);
   }
}

static void
submit(void *command, size_t size)
{
   check(virgl_renderer_submit_cmd(command, context_id, (int)size / 4), "submit");
}

static void
expect_head(const atomic_uint *head, uint32_t expected)
{
   for (unsigned i = 0; i < 500; ++i) {
      if (atomic_load(head) == expected)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Expected head %u, got %u\n", expected, atomic_load(head));
   exit(3);
}

static void
create_ring(void)
{
   struct npt_cmd_create_ring create = {
      .header = { .cmd_type = RING_CMD(CREATE), .cmd_size = sizeof(create) },
      .ring_id = ring_id, .res_id = resource_id,
      .head_offset = head_offset, .tail_offset = tail_offset, .status_offset = status_offset,
      .buffer_offset = buffer_offset, .buffer_size = buffer_bytes,
      .extra_offset = extra_offset, .extra_size = 8, .idle_timeout = 1000,
   };
   struct npt_cmd_submit_virtqueue_seqno signal = {
      .header = { .cmd_type = RING_CMD(SUBMIT_VQ_SEQNO), .cmd_size = sizeof(signal) },
      .ring_id = ring_id, .seqno = virtqueue_seqno,
   };

   submit(&create, sizeof(create));
   submit(&signal, sizeof(signal));
}

static void
expect_refusal(const struct virgl_renderer_neptune_ring_state *state)
{
   if (virgl_renderer_neptune_restore_drained_ring(context_id, state) == 0) {
      fprintf(stderr, "Worker accepted inconsistent or duplicate ring state\n");
      exit(4);
   }
}

static void
restore_ring(uint8_t *bytes, struct virgl_renderer_neptune_ring_state state)
{
   atomic_uint *tail = (atomic_uint *)(bytes + tail_offset);
   atomic_uint *status = (atomic_uint *)(bytes + status_offset);
   const uint32_t saved_head = state.head;
   const uint32_t saved_status = atomic_load(status);
   state.head += 8;

   expect_refusal(&state);
   state.head = saved_head;
   atomic_store(tail, saved_head + 8);
   expect_refusal(&state);
   atomic_store(tail, saved_head);
   atomic_store(status, saved_status | NPT_RING_STATUS_FATAL_BIT);
   expect_refusal(&state);
   atomic_store(status, saved_status);

   /* The new worker must skip bytes already interpreted by the old one. */
   memset(bytes + buffer_offset, 0xff, saved_head);
   check(virgl_renderer_neptune_restore_drained_ring(context_id, &state), "restore");
   expect_refusal(&state);
}

struct checkpoint {
   struct virgl_renderer_neptune_texture_state texture;
   struct virgl_renderer_neptune_ring_state ring_state;
   struct virgl_renderer_neptune_reply_stream_state control_reply;
   struct virgl_renderer_neptune_d3d11_checkpoint graph;
   uint8_t graph_bytes[graph_bytes];
   uint32_t texels[texel_count];
   uint8_t ring[blob_bytes];
};

static void
append32(uint8_t **cursor, uint32_t value)
{
   memcpy(*cursor, &value, sizeof(value));
   *cursor += sizeof(value);
}

static void
append64(uint8_t **cursor, uint64_t value)
{
   memcpy(*cursor, &value, sizeof(value));
   *cursor += sizeof(value);
}

static void
create_probe_texture(uint64_t texture, DXGI_FORMAT format, D3D11_USAGE usage,
                     uint32_t bind, uint32_t cpu_access, uint32_t mips, uint32_t misc)
{
   uint64_t words[24] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append64(&cursor, 1); /* pDesc present */
   append32(&cursor, tex_width);
   append32(&cursor, tex_height);
   append32(&cursor, mips);
   append32(&cursor, 1); /* array size */
   append32(&cursor, format);
   append32(&cursor, 1); /* sample count */
   append32(&cursor, 0); /* sample quality */
   append32(&cursor, usage);
   append32(&cursor, bind);
   append32(&cursor, cpu_access);
   append32(&cursor, misc);
   append64(&cursor, 0); /* pInitialData absent */
   append64(&cursor, texture);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateTexture2D),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
create_device(bool create_texture)
{
   /* Use the same Wire2 commands and guest-minted ids as Neptune clients. */
   uint64_t words[24] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append64(&cursor, 0); /* adapter */
   append32(&cursor, D3D_DRIVER_TYPE_HARDWARE);
   append64(&cursor, 0); /* software module */
   append32(&cursor, 0); /* flags */
   append64(&cursor, 0); /* feature level array */
   append32(&cursor, 0); /* feature level count */
   append32(&cursor, D3D11_SDK_VERSION);
   append64(&cursor, device_id);
   append64(&cursor, immediate_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE_TOPLEVEL(2, 0),
      .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

   if (create_texture)
      create_probe_texture(texture_id, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_USAGE_DEFAULT,
                           D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, 1, 0);
}

#define CONTEXT_CMD(method) NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11DeviceContext, \
                                         NPT_METHOD_ID3D11DeviceContext_ ## method)

static void
create_bound_target(void)
{
   uint64_t words[8] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append64(&cursor, texture_id);
   append64(&cursor, 0); /* default RTV descriptor */
   append64(&cursor, view_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateRenderTargetView),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

   cursor = base + sizeof(*header);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, view_id);
   append64(&cursor, 0); /* no depth-stencil target */
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(OMSetRenderTargets),
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
expect_bound_target(uint8_t *bytes)
{
   const uint32_t offset = control_offset + reply_size;
   memset(bytes + offset, 0, reply_size);
   struct npt_cmd_set_reply_stream stream = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                            NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
         .cmd_size = sizeof(stream),
      },
      .res_id = resource_id, .offset = offset, .size = reply_size,
   };
   submit(&stream, sizeof(stream));

   uint64_t words[8] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, view_id + 100); /* canonical getter should return the old ID */
   append64(&cursor, 0);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(OMGetRenderTargets), .cmd_flags = NPT_CMD_FLAG_REPLY,
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
   for (unsigned i = 0; i < 500; ++i) {
      uint64_t names[2];
      memcpy(names, bytes + offset + sizeof(struct npt_reply_header) + sizeof(uint64_t), sizeof(names));
      if (names[0] == view_id && names[1] == view_id)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Bound render target did not return its original identity\n");
   exit(21);
}

static size_t
write_clear_command(uint64_t *words)
{
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append64(&cursor, view_id);
   append64(&cursor, 4);
   const float rgba[4] = {1, 0, 1, 1};
   memcpy(cursor, rgba, sizeof(rgba));
   cursor += sizeof(rgba);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(ClearRenderTargetView),
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   return header->cmd_size;
}

static const D3D11_SAMPLER_DESC sampler_desc = {
   .Filter = D3D11_FILTER_MIN_MAG_MIP_POINT,
   .AddressU = D3D11_TEXTURE_ADDRESS_CLAMP,
   .AddressV = D3D11_TEXTURE_ADDRESS_CLAMP,
   .AddressW = D3D11_TEXTURE_ADDRESS_CLAMP,
   .MaxAnisotropy = 1,
   .ComparisonFunc = D3D11_COMPARISON_NEVER,
   .MaxLOD = 7,
};

static void
create_bound_sampler(void)
{
   uint64_t words[16] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   const size_t border = offsetof(D3D11_SAMPLER_DESC, BorderColor);

   append64(&cursor, 1);
   memcpy(cursor, &sampler_desc, border);
   cursor += border;
   append64(&cursor, 4);
   memcpy(cursor, (const uint8_t *)&sampler_desc + border, sizeof(sampler_desc) - border);
   cursor += sizeof(sampler_desc) - border;
   append64(&cursor, sampler_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateSamplerState),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

   cursor = base + sizeof(*header);
   append32(&cursor, sampler_slot);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, sampler_id);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(PSSetSamplers),
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
expect_bound_sampler(uint8_t *bytes)
{
   const uint32_t offset = control_offset + reply_size;
   struct npt_cmd_set_reply_stream stream = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                            NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
         .cmd_size = sizeof(stream),
      },
      .res_id = resource_id, .offset = offset, .size = reply_size,
   };
   memset(bytes + offset, 0, reply_size);
   submit(&stream, sizeof(stream));

   uint64_t words[8] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append32(&cursor, sampler_slot);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, sampler_id + 100);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(PSGetSamplers), .cmd_flags = NPT_CMD_FLAG_REPLY,
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
   bool bound = false;
   for (unsigned i = 0; i < 500; ++i) {
      uint64_t id;
      memcpy(&id, bytes + offset + sizeof(struct npt_reply_header) + sizeof(uint64_t),
             sizeof(id));
      if (id == sampler_id) {
         bound = true;
         break;
      }
      usleep(1000);
   }
   if (!bound) {
      fprintf(stderr, "Pixel sampler did not return its original identity\n");
      exit(33);
   }

   memset(bytes + offset, 0, reply_size);
   submit(&stream, sizeof(stream));
   struct npt_command_header get_desc = {
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11SamplerState,
                              NPT_METHOD_ID3D11SamplerState_GetDesc),
      .cmd_flags = NPT_CMD_FLAG_REPLY, .object_id = sampler_id,
      .cmd_size = sizeof(get_desc),
   };
   submit(&get_desc, sizeof(get_desc));
   const size_t max_lod = sizeof(struct npt_reply_header) + 2 * sizeof(uint64_t) +
      offsetof(D3D11_SAMPLER_DESC, MaxLOD);
   for (unsigned i = 0; i < 500; ++i) {
      float actual;
      memcpy(&actual, bytes + offset + max_lod, sizeof(actual));
      if (actual == sampler_desc.MaxLOD)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Pixel sampler descriptor did not survive restore\n");
   exit(33);
}

static void
create_bound_rasterizer(void)
{
   const D3D11_RASTERIZER_DESC desc = {
      .FillMode = D3D11_FILL_SOLID,
      .CullMode = D3D11_CULL_NONE,
      .DepthBias = 1,
      .DepthClipEnable = 1,
   };
   uint64_t words[16] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append64(&cursor, 1);
   memcpy(cursor, &desc, sizeof(desc));
   cursor += sizeof(desc);
   append64(&cursor, rasterizer_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateRasterizerState),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

   cursor = base + sizeof(*header);
   append64(&cursor, rasterizer_id);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(RSSetState), .object_id = immediate_id,
      .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
expect_bound_rasterizer(uint8_t *bytes)
{
   const uint32_t offset = control_offset + reply_size;
   struct npt_cmd_set_reply_stream stream = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                            NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
         .cmd_size = sizeof(stream),
      },
      .res_id = resource_id, .offset = offset, .size = reply_size,
   };
   memset(bytes + offset, 0, reply_size);
   submit(&stream, sizeof(stream));
   struct {
      struct npt_command_header header;
      uint64_t requested_id;
   } get = {
      .header = {
         .cmd_type = CONTEXT_CMD(RSGetState), .cmd_flags = NPT_CMD_FLAG_REPLY,
         .object_id = immediate_id, .cmd_size = sizeof(get),
      },
      .requested_id = rasterizer_id + 100,
   };
   submit(&get, sizeof(get));
   for (unsigned i = 0; i < 500; ++i) {
      uint64_t id;
      memcpy(&id, bytes + offset + sizeof(struct npt_reply_header), sizeof(id));
      if (id == rasterizer_id)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Rasterizer state did not return its original identity\n");
   exit(34);
}

static const uint32_t buffer_data[] = {
   0x98765432, 0x05a3f911, 0x6412dd63, 0x1147b09c,
   0x2087f017, 0xbb24f03e, 0x46df5181, 0x7bc12dd7,
};

static void
create_probe_buffer(uint64_t buffer, const D3D11_BUFFER_DESC *desc)
{
   uint64_t words[14] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append64(&cursor, 1);
   memcpy(cursor, desc, sizeof(*desc));
   cursor += sizeof(*desc);
   append64(&cursor, 0);
   append64(&cursor, buffer);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateBuffer),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

}

static void
create_bound_buffer(void)
{
   const D3D11_BUFFER_DESC desc = {
      .ByteWidth = sizeof(buffer_data), .Usage = D3D11_USAGE_DEFAULT,
      .BindFlags = D3D11_BIND_CONSTANT_BUFFER,
   };
   create_probe_buffer(buffer_id, &desc);
   struct {
      struct npt_cmd_resource_update cmd;
      uint32_t data[sizeof(buffer_data) / sizeof(buffer_data[0])];
   } update = {
      .cmd = {
         .header = {
            .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_RESOURCE,
                                               NPT_TRANSPORT_RESOURCE_UPDATE),
            .object_id = buffer_id, .cmd_size = sizeof(update),
         },
         .row_pitch = sizeof(buffer_data), .byte_size = sizeof(buffer_data),
         .context_id = immediate_id,
      },
   };
   memcpy(update.data, buffer_data, sizeof(buffer_data));
   submit(&update, sizeof(update));
   uint64_t words[8] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append32(&cursor, constant_slot);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, buffer_id);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(PSSetConstantBuffers), .object_id = immediate_id,
      .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
expect_graph_bytes(const void *image, size_t bytes, const void *expected, size_t size,
                   const char *description)
{
   const uint8_t *data = image;
   for (size_t i = 0; i + size <= bytes; i++) {
      if (!memcmp(data + i, expected, size))
         return;
   }
   fprintf(stderr, "%s contents were missing from the restored graph\n", description);
   exit(36);
}

static void
create_shader(const char *path, uint32_t type, uint64_t id)
{
   uint64_t words[512] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header) + sizeof(uint64_t);
   FILE *file = fopen(path, "rb");
   if (!file)
      exit(30);
   const size_t size = fread(cursor, 1, sizeof(words) - sizeof(*header) - 4 * sizeof(uint64_t), file);
   if (ferror(file) || !feof(file) || fclose(file) || !size || size % 4)
      exit(31);
   uint8_t *count = base + sizeof(*header);
   append64(&count, size);
   cursor += size;
   append64(&cursor, size); /* BytecodeLength */
   append64(&cursor, 0); /* class linkage */
   append64(&cursor, id);
   *header = (struct npt_command_header){
      .cmd_type = type, .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
bind_shader(uint32_t type, uint64_t id)
{
   uint64_t words[6] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append64(&cursor, id);
   append64(&cursor, 0); /* class instances array */
   append32(&cursor, 0);
   *header = (struct npt_command_header){
      .cmd_type = type, .object_id = immediate_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

struct triangle_draw {
   struct npt_command_header header;
   uint32_t count, start;
};

static const struct triangle_draw draw_triangle = {
   .header = {
      .cmd_type = CONTEXT_CMD(Draw), .object_id = immediate_id,
      .cmd_size = sizeof(struct triangle_draw),
   },
   .count = 3,
};

static void
create_draw_pipeline(const char *vertex, const char *pixel)
{
   create_shader(vertex, NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                                      NPT_METHOD_ID3D11Device_CreateVertexShader), vertex_id);
   create_shader(pixel, NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                                     NPT_METHOD_ID3D11Device_CreatePixelShader), pixel_id);
   bind_shader(CONTEXT_CMD(VSSetShader), vertex_id);
   bind_shader(CONTEXT_CMD(PSSetShader), pixel_id);

   uint64_t words[8] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append32(&cursor, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(IASetPrimitiveTopology),
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

   cursor = base + sizeof(*header);
   append32(&cursor, 1);
   append64(&cursor, 1);
   const float viewport[6] = {1, 1, 2, 2, 0, 1};
   memcpy(cursor, viewport, sizeof(viewport));
   cursor += sizeof(viewport);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(RSSetViewports), .object_id = immediate_id,
      .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
   struct triangle_draw draw = draw_triangle;
   submit(&draw, sizeof(draw));
}

static void
mark_expected_triangle(uint32_t *texels)
{
   for (unsigned y = 1; y < 3; y++) {
      for (unsigned x = 1; x < 3; x++)
         texels[y * tex_width + x] = 0xffffff00u;
   }
}

static void
create_deferred_context(void)
{
   uint64_t words[6] = {0};
   uint8_t *base = (void *)words;
   struct npt_command_header *header = (void *)base;
   uint8_t *cursor = base + sizeof(*header);
   append32(&cursor, 0);
   append64(&cursor, deferred_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateDeferredContext),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
release_object(uint64_t id)
{
   struct npt_command_header release = {
      .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_COM,
                                         NPT_TRANSPORT_COM_RELEASE),
      .object_id = id, .cmd_size = sizeof(release),
   };
   submit(&release, sizeof(release));
}

static void
expect_interface_reply(uint8_t *bytes, void *request, size_t size, size_t extra,
                       uint64_t id, uint64_t primary, unsigned type)
{
   const uint32_t offset = control_offset + reply_size;
   struct npt_cmd_set_reply_stream stream = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                            NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
         .cmd_size = sizeof(stream),
      },
      .res_id = resource_id, .offset = offset, .size = reply_size,
   };
   memset(bytes + offset, 0, reply_size);
   submit(&stream, sizeof(stream));
   submit(request, size);
   for (unsigned i = 0; i < 500; ++i) {
      struct npt_cmd_com_query_interface_reply reply;
      memcpy(&reply.header, bytes + offset, sizeof(reply.header));
      memcpy(&reply.ref, bytes + offset + sizeof(reply.header) + extra, sizeof(reply.ref));
      if (!reply.header.cmd_return && reply.ref.id == id &&
          reply.ref.primary_id == primary && reply.ref.type == type)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Object %llu did not return interface type %u\n",
           (unsigned long long)id, type);
   exit(35);
}

static void
request_interface(uint8_t *bytes, uint64_t primary, uint64_t id, const GUID *iid, unsigned type)
{
   struct npt_cmd_com_query_interface query = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_COM,
                                            NPT_TRANSPORT_COM_QUERY_INTERFACE),
         .cmd_flags = NPT_CMD_FLAG_REPLY, .object_id = primary, .cmd_size = sizeof(query),
      },
      .iid = *iid, .guest_id = id == primary ? id + 100 : id,
   };
   expect_interface_reply(bytes, &query, sizeof(query), 0, id, primary, type);
   if (id == primary)
      release_object(id);
}

static void
expect_device5_context(uint8_t *bytes)
{
   struct {
      struct npt_command_header header;
      uint64_t requested_id;
   } get = {
      .header = {
         .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device3,
                                 NPT_METHOD_ID3D11Device3_GetImmediateContext3),
         .cmd_flags = NPT_CMD_FLAG_REPLY, .object_id = device_id, .cmd_size = sizeof(get),
      },
      .requested_id = immediate_id + 100,
   };
   expect_interface_reply(bytes, &get, sizeof(get), 0, immediate_id, immediate_id,
                          NPT_OBJECT_TYPE_ID3D11DEVICECONTEXT4);
   release_object(immediate_id);
}

static void
expect_tessellation_shader(uint8_t *bytes, uint32_t method, uint64_t id, unsigned type)
{
   struct {
      struct npt_command_header header;
      uint64_t requested_id, class_instances, class_count;
   } get = {
      .header = {
         .cmd_type = method, .cmd_flags = NPT_CMD_FLAG_REPLY,
         .object_id = immediate_id, .cmd_size = sizeof(get),
      },
      .requested_id = id + 100,
   };
   expect_interface_reply(bytes, &get, sizeof(get), 0, id, id, type);
   release_object(id);
}

static void
create_probe_fence(uint8_t *bytes)
{
   uint64_t words[10] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append64(&cursor, fence_initial);
   append32(&cursor, D3D11_FENCE_FLAG_NONE);
   append64(&cursor, 1);
   memcpy(cursor, &NPT_IID_ID3D11Fence, sizeof(GUID));
   cursor += sizeof(GUID);
   append64(&cursor, fence_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device5,
                              NPT_METHOD_ID3D11Device5_CreateFence),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
   request_interface(bytes, fence_id, fence_id, &NPT_IID_ID3D11Fence, NPT_OBJECT_TYPE_ID3D11FENCE);
   struct npt_d3d11_fence_feedback_slot *slot = (void *)(bytes + fence_offset);
   atomic_store(&slot->completed_value, fence_initial);
   struct npt_cmd_register_fence_feedback registration = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_FEEDBACK,
                                            NPT_TRANSPORT_FEEDBACK_REGISTER_FENCE),
         .object_id = fence_id, .cmd_size = sizeof(registration),
      },
      .fb_res_id = resource_id, .fb_offset = fence_offset, .fence_api = NPT_FENCE_FEEDBACK_API_D3D11,
   };
   submit(&registration, sizeof(registration));
}

static void
expect_restored_fence(uint8_t *bytes)
{
   const uint32_t offset = control_offset + reply_size;
   struct npt_cmd_set_reply_stream stream = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                            NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
         .cmd_size = sizeof(stream),
      },
      .res_id = resource_id, .offset = offset, .size = reply_size,
   };
   struct npt_command_header get = {
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Fence,
                              NPT_METHOD_ID3D11Fence_GetCompletedValue),
      .cmd_flags = NPT_CMD_FLAG_REPLY, .object_id = fence_id, .cmd_size = sizeof(get),
   };
   memset(bytes + offset, 0, reply_size);
   submit(&stream, sizeof(stream));
   submit(&get, sizeof(get));
   for (unsigned i = 0; i < 500; ++i) {
      uint64_t value;
      memcpy(&value, bytes + offset + sizeof(struct npt_reply_header), sizeof(value));
      if (value == fence_initial)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Fence did not retain the completed timeline value\n");
   exit(36);
}

static void
advance_restored_fence(uint8_t *bytes)
{
   struct {
      struct npt_command_header header;
      uint64_t id, value;
   } signal = {
      .header = {
         .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11DeviceContext4,
                                 NPT_METHOD_ID3D11DeviceContext4_Signal),
         .object_id = immediate_id, .cmd_size = sizeof(signal),
      },
      .id = fence_id, .value = fence_resumed,
   };
   struct npt_command_header flush = {
      .cmd_type = CONTEXT_CMD(Flush), .object_id = immediate_id, .cmd_size = sizeof(flush),
   };
   submit(&signal, sizeof(signal));
   submit(&flush, sizeof(flush));
   struct npt_d3d11_fence_feedback_slot *slot = (void *)(bytes + fence_offset);
   for (unsigned i = 0; i < 500; ++i) {
      if (atomic_load(&slot->completed_value) == fence_resumed)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Restored fence did not publish new completion to its original feedback slot\n");
   exit(37);
}

static void
expect_constant_buffer(uint8_t *bytes)
{
   uint64_t words[8] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append32(&cursor, constant_slot);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, buffer_id + 100);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(PSGetConstantBuffers), .cmd_flags = NPT_CMD_FLAG_REPLY,
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   expect_interface_reply(bytes, base, header->cmd_size, sizeof(uint64_t),
                          buffer_id, buffer_id, NPT_OBJECT_TYPE_ID3D11BUFFER);
   release_object(buffer_id);
}

static void
create_bound_shader_view(uint8_t *bytes, uint64_t resource, uint64_t view,
                         uint32_t slot, bool raw)
{
   uint64_t words[8] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append64(&cursor, resource);
   append64(&cursor, raw);
   if (raw) {
      append32(&cursor, DXGI_FORMAT_R32_TYPELESS);
      append32(&cursor, D3D11_SRV_DIMENSION_BUFFEREX);
      append32(&cursor, 1);
      append32(&cursor, 3);
      append32(&cursor, D3D11_BUFFEREX_SRV_FLAG_RAW);
   }
   append64(&cursor, view);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateShaderResourceView),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
   request_interface(bytes, view, view,
                     &NPT_IID_ID3D11ShaderResourceView1, NPT_OBJECT_TYPE_ID3D11SHADERRESOURCEVIEW1);

   cursor = base + sizeof(*header);
   append32(&cursor, slot);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, view);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(PSSetShaderResources), .object_id = immediate_id,
      .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
create_bound_input_layout(const char *vertex)
{
   uint64_t words[512] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   static const char semantic[12] = "POSITION";
   append64(&cursor, 1);
   append64(&cursor, sizeof("POSITION"));
   memcpy(cursor, semantic, sizeof(semantic));
   cursor += sizeof(semantic);
   append32(&cursor, 0); /* semantic index */
   append32(&cursor, DXGI_FORMAT_R32G32B32_FLOAT);
   append32(&cursor, 0); /* input slot */
   append32(&cursor, 0); /* byte offset */
   append32(&cursor, D3D11_INPUT_PER_VERTEX_DATA);
   append32(&cursor, 0); /* instance step rate */
   append32(&cursor, 1); /* element count */
   uint8_t *count = cursor;
   cursor += sizeof(uint64_t);
   FILE *file = fopen(vertex, "rb");
   if (!file)
      exit(30);
   const size_t size = fread(cursor, 1, sizeof(words) - (cursor - base) - 2 * sizeof(uint64_t), file);
   if (ferror(file) || !feof(file) || fclose(file) || !size || size % 4)
      exit(31);
   append64(&count, size);
   cursor += size;
   append64(&cursor, size);
   append64(&cursor, input_layout_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateInputLayout),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);

   cursor = base + sizeof(*header);
   append64(&cursor, input_layout_id);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(IASetInputLayout), .object_id = immediate_id,
      .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

static void
expect_input_layout(uint8_t *bytes)
{
   struct {
      struct npt_command_header header;
      uint64_t requested_id;
   } get = {
      .header = {
         .cmd_type = CONTEXT_CMD(IAGetInputLayout), .cmd_flags = NPT_CMD_FLAG_REPLY,
         .object_id = immediate_id, .cmd_size = sizeof(get),
      },
      .requested_id = input_layout_id + 100,
   };
   expect_interface_reply(bytes, &get, sizeof(get), 0,
                          input_layout_id, input_layout_id, NPT_OBJECT_TYPE_ID3D11INPUTLAYOUT);
   release_object(input_layout_id);
}

static void
expect_shader_view(uint8_t *bytes, uint64_t view, uint32_t slot)
{
   uint64_t words[8] = {0};
   uint8_t *base = (void *)words, *cursor = base + sizeof(struct npt_command_header);
   struct npt_command_header *header = (void *)base;
   append32(&cursor, slot);
   append32(&cursor, 1);
   append64(&cursor, 1);
   append64(&cursor, view + 100);
   *header = (struct npt_command_header){
      .cmd_type = CONTEXT_CMD(PSGetShaderResources), .cmd_flags = NPT_CMD_FLAG_REPLY,
      .object_id = immediate_id, .cmd_size = cursor - base,
   };
   expect_interface_reply(bytes, base, header->cmd_size, sizeof(uint64_t),
                          view, view, NPT_OBJECT_TYPE_ID3D11SHADERRESOURCEVIEW1);
   release_object(view);
}

struct texture_update {
   struct npt_cmd_resource_update command;
   uint32_t texels[texel_count];
};

static const uint8_t alpha_texels[texel_count + tex_width / 2] = {
   0x07, 0x18, 0x29, 0x3a, 0x4b, 0x5c, 0x6d, 0x7e, 0x8f, 0x90, 0xa1, 0xb2,
   0x5f, 0x0d, /* level 1 */
};

static const uint8_t staging_texels[texel_count] = {
   0xc3, 0xb2, 0xa1, 0x90, 0x8f, 0x7e, 0x6d, 0x5c, 0x4b, 0x3a, 0x29, 0x18,
};

static const uint16_t integer_texels[texel_count] = {
   0xff01, 0x0203, 0x4104, 0x0506, 0x0708, 0x8809, 0x0a0b, 0x0c0d, 0x0e0f, 0x1011, 0xabbb, 0xcdef,
};

static const uint32_t mip_target_texels[texel_count + tex_width / 2] = {
   0xff160172, 0xff256282, 0xff3693a2, 0xff46b4b2, 0xff53c641, 0xffb07925,
   0xffe6f791, 0xffc80a63, 0xff920d21, 0xffddfe74, 0xffce453b, 0xff8a920d,
   0xff13579b, 0xff2468ac, /* level 1 */
};

static void
write_probe_texture(uint64_t texture, const void *texels, uint32_t level,
                    uint32_t row_pitch, uint32_t size)
{
   struct {
      struct npt_cmd_resource_update command;
      uint8_t texels[texel_count * sizeof(uint32_t)];
   } update = {
      .command = {
         .header = {
            .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_RESOURCE,
                                               NPT_TRANSPORT_RESOURCE_UPDATE),
            .object_id = texture,
            .cmd_size = sizeof(struct npt_cmd_resource_update) + ((size + 7u) & ~7u),
         },
         .subresource = level, .row_pitch = row_pitch,
         .byte_size = size, .context_id = immediate_id,
      },
   };
   memcpy(update.texels, texels, size);
   submit(&update, update.command.header.cmd_size);
}

static struct texture_update
texture_update(bool resumed)
{
   struct texture_update update = {
      .command = {
         .header = {
            .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_RESOURCE,
                                               NPT_TRANSPORT_RESOURCE_UPDATE),
            .object_id = texture_id, .cmd_size = sizeof(update),
         },
         .row_pitch = tex_width * sizeof(uint32_t), .byte_size = sizeof(update.texels),
         .context_id = immediate_id,
      },
   };
   for (uint32_t i = 0; i < texel_count; ++i)
      update.texels[i] = (resumed ? 0xff630000u : 0xff002a00u) | i;
   return update;
}

static void
expect_pixels(const void *actual, const void *expected)
{
   if (memcmp(actual, expected, texel_count * sizeof(uint32_t))) {
      const uint32_t *got = actual;
      const uint32_t *want = expected;
      fprintf(stderr, "D3D11 texture contents differ\n");
      for (unsigned i = 0; i < texel_count; i++)
         fprintf(stderr, "pixel %u: got %08x expected %08x\n", i, got[i], want[i]);
      exit(6);
   }
}

static void *
allocate_blob(uint32_t id)
{
   const uint64_t capacity = id == graph_id ? graph_bytes : blob_bytes;
   const struct virgl_renderer_resource_create_blob_args create_blob = {
      .res_handle = id, .ctx_id = context_id,
      .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
      .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE, .size = capacity,
   };
   check(virgl_renderer_resource_create_blob(&create_blob), "blob");
   void *memory;
   uint64_t size;
   check(virgl_renderer_resource_map(id, &memory, &size), "map");
   if (size != capacity)
      exit(1);
   return memory;
}

static void
notify_ring(void)
{
   struct npt_cmd_notify_ring notify = {
      .header = { .cmd_type = RING_CMD(NOTIFY), .cmd_size = sizeof(notify) },
      .ring_id = ring_id,
   };
   submit(&notify, sizeof(notify));
}

static uint32_t
enqueue(uint8_t *bytes, uint32_t tail, const void *packet, size_t size)
{
   if (tail + size > buffer_bytes)
      exit(1);
   memcpy(bytes + buffer_offset + tail, packet, size);
   return tail + size;
}

static struct npt_command_header
texture_description(void)
{
   const struct npt_command_header command = {
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Texture2D,
                              NPT_METHOD_ID3D11Texture2D_GetDesc),
      .cmd_flags = NPT_CMD_FLAG_REPLY, .object_id = texture_id, .cmd_size = sizeof(command),
   };
   return command;
}

static void
expect_description(const uint8_t *bytes, uint32_t position)
{
   uint32_t description[6];
   memcpy(description, bytes + position, sizeof(description));
   const struct npt_command_header command = texture_description();
   if (description[0] != command.cmd_type ||
       description[1] || description[2] != 1 || description[3] ||
       description[4] != tex_width || description[5] != tex_height)
      exit(10);
}

static void
expect_probe_texture_desc(uint8_t *bytes, uint64_t id, DXGI_FORMAT format, D3D11_USAGE usage,
                          uint32_t bind, uint32_t cpu, uint32_t mips, uint32_t misc)
{
   const uint32_t offset = control_offset + reply_size;
   struct npt_cmd_set_reply_stream stream = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                            NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
         .cmd_size = sizeof(stream),
      },
      .res_id = resource_id, .offset = offset, .size = reply_size,
   };
   struct npt_command_header get = texture_description();
   get.object_id = id;
   memset(bytes + offset, 0, reply_size);
   submit(&stream, sizeof(stream));
   submit(&get, sizeof(get));
   for (unsigned i = 0; i < 500; ++i) {
      uint32_t desc[11];
      memcpy(desc, bytes + offset + sizeof(struct npt_reply_header) + sizeof(uint64_t), sizeof(desc));
      if (desc[0] == tex_width && desc[1] == tex_height && desc[2] == mips && desc[4] == format &&
          desc[7] == usage && desc[8] == bind && desc[9] == cpu && desc[10] == misc)
         return;
      usleep(1000);
   }
   fprintf(stderr, "Restored texture descriptor differs for object %llu\n", (unsigned long long)id);
   exit(38);
}

static struct virgl_renderer_neptune_ring_state
freeze_rings(const void *metadata, struct virgl_renderer_neptune_reply_stream_state *control)
{
   struct virgl_renderer_neptune_ring_checkpoint checkpoint = {
      .version = VIRGL_RENDERER_NEPTUNE_RING_STATE_VERSION, .state_resource_id = checkpoint_id,
   };
   check(virgl_renderer_neptune_checkpoint_rings(
            context_id, VIRGL_RENDERER_NEPTUNE_CHECKPOINT_CAPTURE, &checkpoint), "park rings");
   if (checkpoint.ring_count != 1)
      exit(11);

   *control = checkpoint.control_reply;
   struct virgl_renderer_neptune_ring_state state;
   memcpy(&state, metadata, sizeof(state));
   if (state.ring_id != ring_id || state.resource_id != resource_id ||
       state.buffer_offset != buffer_offset || state.virtqueue_seqno != checkpoint_seqno ||
       state.reply.resource_id != resource_id || state.reply.offset != reply_offset)
      exit(12);
   return state;
}

static void
probe_event_registration(uint32_t command)
{
   /* REGISTER and RELEASE have the same header and one 64-bit token. */
   struct npt_cmd_register_event event = {
      .header = {
         .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_EVENT, command),
         .cmd_size = sizeof(event),
      },
      .event_token = 0x1234,
   };
   submit(&event, sizeof(event));
}

int main(int argc, char **argv)
{
   if (argc < 3)
      return 1;
   const bool draw = strncmp(argv[1], "draw-", 5) == 0;
   const bool graph = draw || strncmp(argv[1], "graph-", 6) == 0;
   const char *action = argv[1] + (draw ? 5 : graph ? 6 : 0);
   const bool save = strcmp(action, "save") == 0;
   if ((!save && strcmp(action, "restore") != 0) || argc != (draw && save ? 7 : 3))
      return 1;

   check(virgl_renderer_init(&cookie, VIRGL_RENDERER_NEPTUNE | VIRGL_RENDERER_NO_VIRGL |
                            VIRGL_RENDERER_RENDER_SERVER, &callbacks), "renderer");
   const char name[] = "ring-and-texture-checkpoint";
   check(virgl_renderer_context_create_with_flags(context_id, 7, sizeof(name) - 1, name),
         "context");

   uint8_t *bytes = allocate_blob(resource_id);
   void *transfer = allocate_blob(transfer_id);
   const void *metadata = allocate_blob(checkpoint_id);
   void *graph_memory = graph ? allocate_blob(graph_id) : NULL;
   atomic_uint *head = (atomic_uint *)(bytes + head_offset);
   atomic_uint *tail = (atomic_uint *)(bytes + tail_offset);
   struct checkpoint state = {
      .texture = {
         .version = VIRGL_RENDERER_NEPTUNE_TEXTURE_STATE_VERSION,
         .device_id = device_id, .texture_id = texture_id, .transfer_resource_id = transfer_id,
      },
      .graph = {
         .version = VIRGL_RENDERER_NEPTUNE_D3D11_STATE_VERSION, .state_resource_id = graph_id,
      },
   };
   if (!graph || save)
      create_device(save);
   const struct texture_update initial = texture_update(false);
   const struct texture_update resumed = texture_update(true);
   uint32_t expected_initial[texel_count];
   memcpy(expected_initial, initial.texels, sizeof(expected_initial));
   if (draw)
      mark_expected_triangle(expected_initial);
   struct npt_cmd_wait_virtqueue_seqno wait = {
      .header = { .cmd_type = RING_CMD(WAIT_VQ_SEQNO), .cmd_size = sizeof(wait) },
      .ring_id = ring_id, .seqno = virtqueue_seqno,
   };
   const struct npt_command_header get_desc = texture_description();
   uint32_t end, initial_head;
   if (save) {
      struct texture_update update = initial;
      submit(&update, sizeof(update));
      if (graph) {
         create_bound_target();
         if (draw) {
            request_interface(bytes, device_id, device_id, &NPT_IID_ID3D11Device5,
                              NPT_OBJECT_TYPE_ID3D11DEVICE5);
            request_interface(bytes, immediate_id, immediate_id, &NPT_IID_ID3D11DeviceContext4,
                              NPT_OBJECT_TYPE_ID3D11DEVICECONTEXT4);
            create_probe_fence(bytes);
            request_interface(bytes, view_id, view_id, &NPT_IID_ID3D11RenderTargetView1,
                              NPT_OBJECT_TYPE_ID3D11RENDERTARGETVIEW1);
            request_interface(bytes, device_id, video_device_id, &NPT_IID_ID3D11VideoDevice,
                              NPT_OBJECT_TYPE_ID3D11VIDEODEVICE);
            request_interface(bytes, immediate_id, video_context_id, &NPT_IID_ID3D11VideoContext,
                              NPT_OBJECT_TYPE_ID3D11VIDEOCONTEXT);
            create_probe_texture(sample_texture_id, DXGI_FORMAT_A8_UNORM, D3D11_USAGE_IMMUTABLE,
                                 D3D11_BIND_SHADER_RESOURCE, 0, 2, 0);
            write_probe_texture(sample_texture_id, alpha_texels, 0, tex_width, texel_count);
            write_probe_texture(sample_texture_id, alpha_texels + texel_count, 1, tex_width / 2, tex_width / 2);
            create_probe_texture(staging_texture_id, DXGI_FORMAT_A8_UNORM, D3D11_USAGE_STAGING,
                                 0, D3D11_CPU_ACCESS_READ | D3D11_CPU_ACCESS_WRITE, 1, 0);
            write_probe_texture(staging_texture_id, staging_texels, 0, tex_width, sizeof(staging_texels));
            create_probe_texture(integer_texture_id, DXGI_FORMAT_R16_UINT, D3D11_USAGE_DEFAULT,
                                 D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, 1, 0);
            write_probe_texture(integer_texture_id, integer_texels, 0, tex_width * sizeof(uint16_t),
                                sizeof(integer_texels));
            create_probe_texture(mip_target_id, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_USAGE_DEFAULT,
                                 D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, 2,
                                 D3D11_RESOURCE_MISC_GENERATE_MIPS);
            write_probe_texture(mip_target_id, mip_target_texels, 0, tex_width * sizeof(uint32_t),
                                texel_count * sizeof(uint32_t));
            write_probe_texture(mip_target_id, mip_target_texels + texel_count, 1,
                                tex_width / 2 * sizeof(uint32_t), tex_width / 2 * sizeof(uint32_t));
            create_bound_shader_view(bytes, sample_texture_id, shader_view_id, shader_view_slot, false);
            const D3D11_BUFFER_DESC raw = {
               .ByteWidth = 32, .Usage = D3D11_USAGE_DEFAULT,
               .BindFlags = D3D11_BIND_SHADER_RESOURCE,
               .MiscFlags = D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS,
            };
            create_probe_buffer(sample_buffer_id, &raw);
            create_bound_shader_view(bytes, sample_buffer_id, buffer_view_id, buffer_view_slot, true);
            create_bound_buffer();
            create_bound_sampler();
            create_bound_rasterizer();
            create_bound_input_layout(argv[3]);
            create_draw_pipeline(argv[3], argv[4]);
            create_shader(argv[5], NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                                                NPT_METHOD_ID3D11Device_CreateHullShader), hull_id);
            create_shader(argv[6], NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                                                NPT_METHOD_ID3D11Device_CreateDomainShader), domain_id);
            bind_shader(CONTEXT_CMD(HSSetShader), hull_id);
            bind_shader(CONTEXT_CMD(DSSetShader), domain_id);
         }
         expect_bound_target(bytes); /* hold a second registration of view_id */
         if (virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, false, &state.graph) == 0)
            return 22;
      }
      struct npt_cmd_set_reply_stream control_stream = {
         .header = {
            .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                               NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
            .cmd_size = sizeof(control_stream),
         },
         .res_id = resource_id, .offset = control_offset, .size = reply_size,
      };
      submit(&control_stream, sizeof(control_stream));
      struct npt_command_header get_control_desc = texture_description();
      submit(&get_control_desc, sizeof(get_control_desc));
      create_ring();
      struct npt_cmd_set_reply_stream stream = {
         .header = {
            .cmd_type = NPT_TRANSPORT_CMD_TYPE(NPT_TRANSPORT_SUBGROUP_CORE,
                                               NPT_TRANSPORT_CORE_SET_REPLY_STREAM),
            .cmd_size = sizeof(stream),
         },
         .res_id = resource_id, .offset = reply_offset, .size = reply_size,
      };
      end = enqueue(bytes, 0, &wait, sizeof(wait));
      end = enqueue(bytes, end, &stream, sizeof(stream));
      end = enqueue(bytes, end, &get_desc, sizeof(get_desc));
      atomic_store(tail, end);
      notify_ring();
      expect_head(head, end);
      expect_description(bytes, reply_offset);

      /* Exercise the in-place recovery used when a higher layer cannot save. */
      struct virgl_renderer_neptune_ring_checkpoint thaw = {
         .version = VIRGL_RENDERER_NEPTUNE_RING_STATE_VERSION, .state_resource_id = resource_id,
      };
      if (virgl_renderer_neptune_checkpoint_rings(context_id, VIRGL_RENDERER_NEPTUNE_CHECKPOINT_CAPTURE, &thaw) == 0)
         return 13;
      /* A command waiting on a future virtqueue sequence cannot be parked.
       * The host must refuse the checkpoint and leave the worker usable. */
      wait.seqno = checkpoint_seqno;
      end = enqueue(bytes, end, &wait, sizeof(wait));
      atomic_store(tail, end);
      notify_ring();
      struct virgl_renderer_neptune_ring_checkpoint blocked = {
         .version = VIRGL_RENDERER_NEPTUNE_RING_STATE_VERSION, .state_resource_id = checkpoint_id,
      };
      if (virgl_renderer_neptune_checkpoint_rings(
             context_id, VIRGL_RENDERER_NEPTUNE_CHECKPOINT_CAPTURE, &blocked) == 0)
         return 20;
      struct npt_cmd_submit_virtqueue_seqno signal = {
         .header = { .cmd_type = RING_CMD(SUBMIT_VQ_SEQNO), .cmd_size = sizeof(signal) },
         .ring_id = ring_id, .seqno = checkpoint_seqno,
      };
      submit(&signal, sizeof(signal));
      expect_head(head, end);
      puts("save: undrained ring refused; original worker continued");
      if (graph)
         create_deferred_context();
      const struct virgl_renderer_neptune_ring_state first = freeze_rings(metadata, &state.control_reply);
      if (first.head != end || first.reply.position != desc_reply_size)
         return 14;
      if (graph) {
         if (virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, false, &state.graph) == 0)
            return 27;
         puts("graph-save: deferred context refused while source rings were parked");
      }
      struct npt_cmd_notify_ring rejected = {
         .header = { .cmd_type = RING_CMD(NOTIFY), .cmd_size = sizeof(rejected) },
         .ring_id = ring_id,
      };
      if (!virgl_renderer_submit_cmd(&rejected, context_id, sizeof(rejected) / 4))
         return 15;
      check(virgl_renderer_neptune_checkpoint_rings(context_id, VIRGL_RENDERER_NEPTUNE_CHECKPOINT_RESUME, &thaw), "thaw after cancel");
      if (graph)
         release_object(deferred_id);
      end = enqueue(bytes, end, &get_desc, sizeof(get_desc));
      atomic_store(tail, end);
      notify_ring();
      expect_head(head, end);
      expect_description(bytes, reply_offset + desc_reply_size);

      if (graph && !draw) {
         probe_event_registration(NPT_TRANSPORT_EVENT_REGISTER);
         probe_event_registration(NPT_TRANSPORT_EVENT_REGISTER);
      }
      state.ring_state = freeze_rings(metadata, &state.control_reply);
      if (state.ring_state.head != end || state.ring_state.reply.position != 2 * desc_reply_size ||
          state.control_reply.resource_id != resource_id || state.control_reply.offset != control_offset ||
          state.control_reply.position != desc_reply_size)
         return 16;
      expect_description(bytes, control_offset);
      if (graph) {
         struct virgl_renderer_neptune_d3d11_checkpoint overlaps = state.graph;
         overlaps.state_resource_id = resource_id;
         if (virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, false, &overlaps) == 0)
            return 29;
         check(virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, false, &state.graph),
               "capture target graph");
         if (state.graph.object_count != (draw ? 22 : 4) ||
             state.graph.state_size >= sizeof(state.graph_bytes)) {
            fprintf(stderr, "Captured %u graph objects in %llu bytes\n",
                    state.graph.object_count, (unsigned long long)state.graph.state_size);
            return 23;
         }
         memcpy(state.graph_bytes, graph_memory, state.graph.state_size);
      }
      check(virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture),
            "capture original texture with its ring parked");
      expect_pixels(transfer, expected_initial);
      memcpy(state.texels, transfer, sizeof(state.texels));
      memcpy(state.ring, bytes, sizeof(state.ring));
      FILE *file = fopen(argv[2], "wbx");
      if (!file || fwrite(&state, sizeof(state), 1, file) != 1 || fclose(file))
         return 5;
      initial_head = 0;
   } else {
      FILE *file = fopen(argv[2], "rb");
      if (!file || fread(&state, sizeof(state), 1, file) != 1 || fclose(file))
         return 5;
      memcpy(transfer, state.texels, sizeof(state.texels));
      expect_pixels(transfer, expected_initial);

      if (graph) {
         if (state.graph.state_size > sizeof(state.graph_bytes))
            return 24;
         memcpy(graph_memory, state.graph_bytes, state.graph.state_size);
         struct virgl_renderer_neptune_d3d11_checkpoint truncated = state.graph;
         truncated.state_size--;
         if (virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, true, &truncated) == 0)
            return 25;

         /* A trailing byte passes the header checks but must fail after
          * constructing the objects. The clean image must then load in
          * this same worker with no staged registrations left behind. */
         const size_t byte_count_offset = 4 * sizeof(uint32_t);
         struct virgl_renderer_neptune_d3d11_checkpoint trailing = state.graph;
         trailing.state_size++;
         memcpy((uint8_t *)graph_memory + byte_count_offset, &trailing.state_size,
                sizeof(trailing.state_size));
         if (virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, true, &trailing) == 0)
            return 28;
         memcpy((uint8_t *)graph_memory + byte_count_offset, &state.graph.state_size,
                sizeof(state.graph.state_size));

         check(virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, true, &state.graph),
               "restore target graph in empty worker");
         if (virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, true, &state.graph) == 0)
            return 26;
         release_object(view_id);
         expect_bound_target(bytes);
         if (draw) {
            expect_device5_context(bytes);
            expect_restored_fence(bytes);
            expect_constant_buffer(bytes);
            expect_shader_view(bytes, shader_view_id, shader_view_slot);
            expect_shader_view(bytes, buffer_view_id, buffer_view_slot);
            expect_input_layout(bytes);
            expect_bound_sampler(bytes);
            expect_bound_rasterizer(bytes);
            expect_probe_texture_desc(bytes, sample_texture_id, DXGI_FORMAT_A8_UNORM, D3D11_USAGE_IMMUTABLE,
                                      D3D11_BIND_SHADER_RESOURCE, 0, 2, 0);
            expect_probe_texture_desc(bytes, staging_texture_id, DXGI_FORMAT_A8_UNORM, D3D11_USAGE_STAGING,
                                      0, D3D11_CPU_ACCESS_READ | D3D11_CPU_ACCESS_WRITE, 1, 0);
            expect_probe_texture_desc(bytes, integer_texture_id, DXGI_FORMAT_R16_UINT, D3D11_USAGE_DEFAULT,
                                      D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, 1, 0);
            expect_probe_texture_desc(bytes, mip_target_id, DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_USAGE_DEFAULT,
                                      D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, 2,
                                      D3D11_RESOURCE_MISC_GENERATE_MIPS);
            expect_tessellation_shader(bytes, CONTEXT_CMD(HSGetShader), hull_id, NPT_OBJECT_TYPE_ID3D11HULLSHADER);
            expect_tessellation_shader(bytes, CONTEXT_CMD(DSGetShader), domain_id, NPT_OBJECT_TYPE_ID3D11DOMAINSHADER);
            bind_shader(CONTEXT_CMD(HSSetShader), 0);
            bind_shader(CONTEXT_CMD(DSSetShader), 0);
         }
      } else {
         struct virgl_renderer_neptune_texture_state invalid = state.texture;
         invalid.width = 0;
         if (virgl_renderer_neptune_transfer_texture(context_id, true, &invalid) == 0)
            return 7;
         check(virgl_renderer_neptune_transfer_texture(context_id, true, &state.texture),
               "restore D3D11 texture");
         if (virgl_renderer_neptune_transfer_texture(context_id, true, &state.texture) == 0)
            return 8;

      }

      memset(transfer, 0, sizeof(state.texels));
      check(virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture),
            "read restored texture");
      expect_pixels(transfer, expected_initial);

      initial_head = state.ring_state.head;
      if (initial_head >= buffer_bytes || state.ring_state.reply.position != 2 * desc_reply_size)
         return 17;
      memcpy(bytes, state.ring, sizeof(state.ring));
      struct virgl_renderer_neptune_ring_checkpoint control = {
         .version = VIRGL_RENDERER_NEPTUNE_RING_STATE_VERSION, .control_reply = state.control_reply,
      };
      control.control_reply.position = control.control_reply.size + 1;
      if (virgl_renderer_neptune_checkpoint_rings(
             context_id, VIRGL_RENDERER_NEPTUNE_CHECKPOINT_RESTORE_CONTROL, &control) == 0)
         return 19;
      control.control_reply = state.control_reply;
      check(virgl_renderer_neptune_checkpoint_rings(
               context_id, VIRGL_RENDERER_NEPTUNE_CHECKPOINT_RESTORE_CONTROL, &control),
            "restore control reply stream");
      struct npt_command_header get_control_desc = texture_description();
      submit(&get_control_desc, sizeof(get_control_desc));
      restore_ring(bytes, state.ring_state);
      expect_description(bytes, control_offset + desc_reply_size);
      if (virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture) == 0)
         return 9;
      if (draw)
         advance_restored_fence(bytes);

      wait.seqno = checkpoint_seqno;
      end = enqueue(bytes, initial_head, &wait, sizeof(wait));
      if (graph) {
         uint64_t clear[8];
         const size_t size = write_clear_command(clear);
         end = enqueue(bytes, end, clear, size);
         if (draw)
            end = enqueue(bytes, end, &draw_triangle, sizeof(draw_triangle));
      } else {
         end = enqueue(bytes, end, &resumed, sizeof(resumed));
      }
      end = enqueue(bytes, end, &get_desc, sizeof(get_desc));
      atomic_store(tail, end);
      notify_ring();
      expect_head(head, end);
      if (graph && !draw)
         probe_event_registration(NPT_TRANSPORT_EVENT_RELEASE);
      const struct virgl_renderer_neptune_ring_state after = freeze_rings(metadata, &state.control_reply);
      if (after.head != end || after.reply.position != 3 * desc_reply_size ||
          state.control_reply.position != 2 * desc_reply_size)
         return 18;
      expect_description(bytes, reply_offset + 2 * desc_reply_size);
      check(virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture),
            "read D3D11 texture after resumed ring update");
      if (graph) {
         uint32_t magenta[texel_count];
         for (unsigned i = 0; i < texel_count; i++)
            magenta[i] = 0xffff00ffu;
         if (draw)
            mark_expected_triangle(magenta);
         expect_pixels(transfer, magenta);
         if (draw) {
            const uint64_t original_size = state.graph.state_size;
            check(virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, false, &state.graph),
                  "capture the restored shaders again");
            if (state.graph.object_count != 22 || state.graph.state_size != original_size)
               return 32;
            expect_graph_bytes(graph_memory, state.graph.state_size, buffer_data, sizeof(buffer_data),
                               "D3D11 constant buffer");
            expect_graph_bytes(graph_memory, state.graph.state_size, alpha_texels, sizeof(alpha_texels),
                               "Immutable A8 texture and mip pixels");
            expect_graph_bytes(graph_memory, state.graph.state_size, staging_texels, sizeof(staging_texels),
                               "Staging A8 texture");
            expect_graph_bytes(graph_memory, state.graph.state_size, integer_texels, sizeof(integer_texels),
                               "R16_UINT texture");
            expect_graph_bytes(graph_memory, state.graph.state_size, mip_target_texels, sizeof(mip_target_texels),
                               "Mip generation render target");
            puts("draw-restore: original VS, PS and viewport rendered four new pixels on the resumed ring");
            puts("draw-restore: original pixel sampler and rasterizer bindings survived in the resumed worker");
            puts("draw-restore: Device5 returned the original immediate Context4 identity");
            puts("draw-restore: the original fence returned its saved value and published a new completion");
            puts("draw-restore: constant buffer binding and bytes survived in the resumed worker");
            puts("draw-restore: original texture and buffer shader views survived in their pixel stage slots");
            puts("draw-restore: immutable and staging A8 textures retain their usage, mip levels and pixel data");
            puts("draw-restore: R16_UINT retains both bytes of each texel");
            puts("draw-restore: the mip generation target retained its flag and both levels");
            puts("draw-restore: the original hull and domain shaders returned from their restored slots");
            puts("draw-restore: original input layout identity survived in its assembler binding");
         } else {
            const uint8_t expected[] = {
               0x34, 0x12, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0,
            };
            const uint64_t saved_size = state.graph.state_size;
            check(virgl_renderer_neptune_checkpoint_d3d11_targets(context_id, false, &state.graph),
                  "recapture graph after one event release");
            if (state.graph.state_size < sizeof(expected) ||
                memcmp((const uint8_t *)graph_memory + state.graph.state_size - sizeof(expected),
                       expected, sizeof(expected))) {
               fprintf(stderr, "Restored event token or registration count differs (saved %llu bytes)\n",
                       (unsigned long long)saved_size);
               exit(39);
            }
            puts("graph-restore: persistent event retains one registration after release");
            puts("graph-restore: original RTV identity and binding survived release; resumed Clear updated the saved texture");
         }
      } else {
         expect_pixels(transfer, resumed.texels);
      }
   }
   printf("%s: ring %u -> %u; reply cursor and D3D11 texture id %u verified\n",
          argv[1], initial_head, end, texture_id);

   if (graph)
      virgl_renderer_resource_unmap(graph_id);
   virgl_renderer_resource_unmap(checkpoint_id);
   virgl_renderer_resource_unmap(transfer_id);
   virgl_renderer_resource_unmap(resource_id);
   virgl_renderer_context_destroy(context_id);
   if (graph)
      virgl_renderer_resource_unref(graph_id);
   virgl_renderer_resource_unref(checkpoint_id);
   virgl_renderer_resource_unref(transfer_id);
   virgl_renderer_resource_unref(resource_id);
   virgl_renderer_cleanup(&cookie);
   return 0;
}
