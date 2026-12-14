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
   device_id = 31, immediate_id = 33, texture_id = 37, transfer_id = 5,
   tex_width = 4, tex_height = 3, texel_count = tex_width * tex_height,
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
restore_ring(uint8_t *bytes, uint32_t saved_head)
{
   atomic_uint *tail = (atomic_uint *)(bytes + tail_offset);
   atomic_uint *status = (atomic_uint *)(bytes + status_offset);
   const uint32_t saved_status = atomic_load(status);
   struct virgl_renderer_neptune_ring_state state = {
      .version = VIRGL_RENDERER_NEPTUNE_RING_STATE_VERSION,
      .resource_id = resource_id, .ring_id = ring_id, .idle_timeout = 1000,
      .virtqueue_seqno = virtqueue_seqno, .head = saved_head + 8,
      .head_offset = head_offset, .tail_offset = tail_offset, .status_offset = status_offset,
      .buffer_offset = buffer_offset, .buffer_size = buffer_bytes,
      .extra_offset = extra_offset, .extra_size = 8,
   };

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

   if (!create_texture)
      return;

   cursor = base + sizeof(*header);
   append64(&cursor, 1); /* pDesc present */
   append32(&cursor, tex_width);
   append32(&cursor, tex_height);
   append32(&cursor, 1); /* mip levels */
   append32(&cursor, 1); /* array size */
   append32(&cursor, DXGI_FORMAT_B8G8R8A8_UNORM);
   append32(&cursor, 1); /* sample count */
   append32(&cursor, 0); /* sample quality */
   append32(&cursor, D3D11_USAGE_DEFAULT);
   append32(&cursor, D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE);
   append32(&cursor, 0); /* CPU access */
   append32(&cursor, 0); /* misc flags */
   append64(&cursor, 0); /* pInitialData absent */
   append64(&cursor, texture_id);
   *header = (struct npt_command_header){
      .cmd_type = NPT_CMD_TYPE(255, NPT_IFACE_ID_ID3D11Device,
                              NPT_METHOD_ID3D11Device_CreateTexture2D),
      .object_id = device_id, .cmd_size = cursor - base,
   };
   submit(base, header->cmd_size);
}

struct texture_update {
   struct npt_cmd_resource_update command;
   uint32_t texels[texel_count];
};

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
      fprintf(stderr, "D3D11 texture contents differ\n");
      exit(6);
   }
}

static void *
allocate_blob(uint32_t id)
{
   const struct virgl_renderer_resource_create_blob_args create_blob = {
      .res_handle = id, .ctx_id = context_id,
      .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
      .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE, .size = blob_bytes,
   };
   check(virgl_renderer_resource_create_blob(&create_blob), "blob");
   void *memory;
   uint64_t size;
   check(virgl_renderer_resource_map(id, &memory, &size), "map");
   if (size != blob_bytes)
      exit(1);
   return memory;
}

int main(int argc, char **argv)
{
   if (argc != 3)
      return 1;
   const bool save = strcmp(argv[1], "save") == 0;
   if (!save && strcmp(argv[1], "restore") != 0)
      return 1;

   check(virgl_renderer_init(&cookie, VIRGL_RENDERER_NEPTUNE | VIRGL_RENDERER_NO_VIRGL |
                            VIRGL_RENDERER_RENDER_SERVER, &callbacks), "renderer");
   const char name[] = "ring-and-texture-checkpoint";
   check(virgl_renderer_context_create_with_flags(context_id, 7, sizeof(name) - 1, name),
         "context");

   uint8_t *bytes = allocate_blob(resource_id);
   void *transfer = allocate_blob(transfer_id);
   struct checkpoint state = {
      .texture = {
         .version = VIRGL_RENDERER_NEPTUNE_TEXTURE_STATE_VERSION,
         .device_id = device_id, .texture_id = texture_id, .transfer_resource_id = transfer_id,
      },
   };
   create_device(save);
   const struct texture_update initial = texture_update(false);
   if (save) {
      struct texture_update update = initial;
      submit(&update, sizeof(update));
      check(virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture),
            "capture original texture");
      expect_pixels(transfer, initial.texels);
      memcpy(state.texels, transfer, sizeof(state.texels));
   } else {
      FILE *file = fopen(argv[2], "rb");
      if (!file || fread(&state, sizeof(state), 1, file) != 1 || fclose(file))
         return 5;
      memcpy(transfer, state.texels, sizeof(state.texels));
      expect_pixels(transfer, initial.texels);

      struct virgl_renderer_neptune_texture_state invalid = state.texture;
      invalid.width = 0;
      if (virgl_renderer_neptune_transfer_texture(context_id, true, &invalid) == 0)
         return 7;
      check(virgl_renderer_neptune_transfer_texture(context_id, true, &state.texture),
            "restore D3D11 texture");
      if (virgl_renderer_neptune_transfer_texture(context_id, true, &state.texture) == 0)
         return 8;
      memset(transfer, 0, sizeof(state.texels));
      check(virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture),
            "read restored texture");
      expect_pixels(transfer, initial.texels);
      memcpy(bytes, state.ring, sizeof(state.ring));
   }

   atomic_uint *head = (atomic_uint *)(bytes + head_offset);
   atomic_uint *tail = (atomic_uint *)(bytes + tail_offset);
   const uint32_t initial_head = atomic_load(head);
   struct npt_cmd_wait_virtqueue_seqno wait = {
      .header = { .cmd_type = RING_CMD(WAIT_VQ_SEQNO), .cmd_size = sizeof(wait) },
      .ring_id = ring_id, .seqno = virtqueue_seqno,
   };
   if (initial_head != (save ? 0 : sizeof(wait)) || atomic_load(tail) != initial_head)
      return 1;
   if (save)
      create_ring();
   else
      restore_ring(bytes, initial_head);

   if (virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture) == 0)
      return 9;

   memcpy(bytes + buffer_offset + initial_head, &wait, sizeof(wait));
   uint32_t end = initial_head + sizeof(wait);
   const struct texture_update resumed = texture_update(true);
   if (!save) {
      memcpy(bytes + buffer_offset + end, &resumed, sizeof(resumed));
      end += sizeof(resumed);
   }
   atomic_store(tail, end);
   struct npt_cmd_notify_ring notify = {
      .header = { .cmd_type = RING_CMD(NOTIFY), .cmd_size = sizeof(notify) },
      .ring_id = ring_id,
   };
   submit(&notify, sizeof(notify));
   expect_head(head, end);

   if (save) {
      memcpy(state.ring, bytes, sizeof(state.ring));
      FILE *file = fopen(argv[2], "wbx");
      if (!file || fwrite(&state, sizeof(state), 1, file) != 1 || fclose(file))
         return 5;
   } else {
      struct npt_cmd_destroy_ring destroy = {
         .header = { .cmd_type = RING_CMD(DESTROY), .cmd_size = sizeof(destroy) },
         .ring_id = ring_id,
      };
      submit(&destroy, sizeof(destroy));
      check(virgl_renderer_neptune_transfer_texture(context_id, false, &state.texture),
            "read texture after resumed ring update");
      expect_pixels(transfer, resumed.texels);
   }
   printf("%s: ring %u -> %u, D3D11 texture id %u contents verified\n",
          argv[1], initial_head, end, texture_id);

   virgl_renderer_resource_unmap(transfer_id);
   virgl_renderer_resource_unmap(resource_id);
   virgl_renderer_context_destroy(context_id);
   virgl_renderer_resource_unref(transfer_id);
   virgl_renderer_resource_unref(resource_id);
   virgl_renderer_cleanup(&cookie);
   return 0;
}
