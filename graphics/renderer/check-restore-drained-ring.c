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

int main(int argc, char **argv)
{
   if (argc != 3)
      return 1;
   const bool save = strcmp(argv[1], "save") == 0;
   if (!save && strcmp(argv[1], "restore") != 0)
      return 1;

   check(virgl_renderer_init(&cookie, VIRGL_RENDERER_NEPTUNE | VIRGL_RENDERER_NO_VIRGL |
                            VIRGL_RENDERER_RENDER_SERVER, &callbacks), "renderer");
   const char name[] = "ring-checkpoint";
   check(virgl_renderer_context_create_with_flags(context_id, 7, sizeof(name) - 1, name),
         "context");

   const struct virgl_renderer_resource_create_blob_args create_blob = {
      .res_handle = resource_id, .ctx_id = context_id,
      .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
      .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE, .size = blob_bytes,
   };
   check(virgl_renderer_resource_create_blob(&create_blob), "blob");
   void *memory;
   uint64_t size;
   check(virgl_renderer_resource_map(resource_id, &memory, &size), "map");
   if (size != blob_bytes)
      return 1;

   uint8_t *bytes = memory;
   if (!save) {
      FILE *file = fopen(argv[2], "rb");
      if (!file || fread(bytes, blob_bytes, 1, file) != 1 || fclose(file))
         return 5;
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

   memcpy(bytes + buffer_offset + initial_head, &wait, sizeof(wait));
   atomic_store(tail, initial_head + sizeof(wait));
   struct npt_cmd_notify_ring notify = {
      .header = { .cmd_type = RING_CMD(NOTIFY), .cmd_size = sizeof(notify) },
      .ring_id = ring_id,
   };
   submit(&notify, sizeof(notify));
   expect_head(head, initial_head + sizeof(wait));
   printf("%s: ring head %u -> %u after WAIT_VQ_SEQNO(%u)\n", argv[1], initial_head,
          atomic_load(head), virtqueue_seqno);

   if (save) {
      FILE *file = fopen(argv[2], "wbx");
      if (!file || fwrite(bytes, blob_bytes, 1, file) != 1 || fclose(file))
         return 5;
   }

   virgl_renderer_resource_unmap(resource_id);
   virgl_renderer_context_destroy(context_id);
   virgl_renderer_resource_unref(resource_id);
   virgl_renderer_cleanup(&cookie);
   return 0;
}
