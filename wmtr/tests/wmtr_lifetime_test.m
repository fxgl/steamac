/* Real-object regression for cross-context pools and pre-dispatch handle validation.
 * Unlike the marshalling loopback's fake integer handles, provenance checks are enabled here. */
#define WMTR_TESTING 1
#include "../src/wmtr_host.m"
static int alive, dispatched, failures;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #c); failures++; } } while (0)
@interface LifetimeProbe : NSObject
@end
@implementation LifetimeProbe
- (instancetype)init { if ((self = [super init])) alive++; return self; }
- (void)dealloc { alive--; [super dealloc]; }
@end
/* Use observable lifetimes for ownership checks, not Metal's private queue retains. */
static id throwing_queue;
@interface QueueProbe : LifetimeProbe
@end
@implementation QueueProbe
- (id)device { return self; }
- (id)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count { return [[QueueProbe alloc] init]; }
- (id)commandBuffer {
  if (self == throwing_queue) [NSException raise:@"QueueProbeFailure" format:@"commandBuffer failed"];
  return nil;
}
@end
static NTSTATUS make_probe(void *p) { ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)[[[LifetimeProbe alloc] init] autorelease]; return 0; }
static NTSTATUS make_owned(void *p) { ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)[[LifetimeProbe alloc] init]; return 0; }
static NTSTATUS query(void *p) { dispatched++; ((struct unixcall_generic_obj_uint64_ret *)p)->ret = 42; return 0; }
static NTSTATUS retain_object(void *p) { [(id)*(uint64_t *)p retain]; return 0; }
static NTSTATUS release_object(void *p) { [(id)*(uint64_t *)p release]; return 0; }
static NTSTATUS noop(void *p) { dispatched++; return 0; }
static NTSTATUS command_buffer(void *p) {
  ((struct unixcall_generic_obj_obj_ret *)p)->ret = (uint64_t)[(id<MTLCommandQueue>)((struct unixcall_generic_obj_obj_ret *)p)->handle commandBuffer]; return 0;
}
static id next_queue; /* the next call 9 returns this queue (+1), as if a new queue reused its address */
static NTSTATUS new_queue(void *p) {
  struct unixcall_generic_obj_uint64_obj_ret *a = p;
  a->ret = next_queue ? (uint64_t)next_queue : (uint64_t)[MTLCreateSystemDefaultDevice() newCommandQueueWithMaxCommandBufferCount:a->arg];
  next_queue = nil; return 0;
}
static uint64_t last_set_queue, last_set;
static NTSTATUS add_residency_set(void *p) {
  last_set_queue = ((struct unixcall_generic_obj_obj_noret *)p)->handle; last_set = ((struct unixcall_generic_obj_obj_noret *)p)->arg; return 0;
}
static NTSTATUS queue(void *p) { ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)[[MTLCreateSystemDefaultDevice() newCommandQueue] autorelease]; return 0; }
static NTSTATUS blit_encoder(void *p) {
  dispatched++;
  struct unixcall_generic_obj_obj_ret *args = p;
  args->ret = (uint64_t)[(id<MTLCommandBuffer>)args->handle blitCommandEncoder];
  return 0;
}
static NTSTATUS end_encoding(void *p) { [(id<MTLCommandEncoder>)*(uint64_t *)p endEncoding]; return 0; }
static NTSTATUS bad_string(void *p) { char buffer[8]; [(id)((struct unixcall_nsstring_getcstring *)p)->str getCString:buffer maxLength:sizeof buffer encoding:NSUTF8StringEncoding]; return 0; }
static uintptr_t sm50_next; static int sm50_destroyed[4];
static NTSTATUS sm50_init(void *p) { *((struct sm50_initialize_params *)p)->shader = (sm50_shader_t)++sm50_next; return 0; }
static NTSTATUS sm50_destroy(void *p) { sm50_destroyed[(uintptr_t)((struct sm50_destroy_params *)p)->shader]++; return 0; }
const void *wmtr_impl_funcs[WMTR_NCALLS] = {[74]=sm50_init, [75]=sm50_destroy, [0]=retain_object, [1]=release_object, [4]=make_owned, [5]=query, [53]=make_probe, [62]=queue, [11]=command_buffer, [9]=new_queue, [137]=add_residency_set, [30]=blit_encoder, [33]=end_encoding, [38]=noop, [8]=bad_string, [92]=query};
uint64_t wmtr_test_present_create_view(void *c, uint64_t hwnd, void *dev, uint64_t *layer) { return 0; }
void wmtr_test_present_release_view(void *c, uint64_t v) {}
static void *blob(void *ctx, uint32_t n, uint64_t *size) { *size = WMTR_RING_BLOB_BYTES; return n ? NULL : ctx; }
static void wake(void *ctx, uint32_t n) {}
static const struct wmtr_host_ops ops = {blob, wake};
static struct wmtr_host *new_host(void) {
  struct wmtr_ring *ring = calloc(1, WMTR_RING_BLOB_BYTES);
  ring->magic = WMTR_RING_MAGIC; ring->version = WMTR_VERSION;
  return wmtr_host_create(ring, &ops, ring);
}
static void destroy_host(struct wmtr_host *h) { void *ring = h->ring; wmtr_host_destroy(h); free(ring); }
static NTSTATUS call(struct wmtr_host *h, uint16_t n, void *params, uint32_t size) {
  uint8_t record[8192] = {0};
  struct wmtr_req_ext *r = (void *)record;
  r->h.call=n; r->h.flags=WMTR_F_SYNC; r->h.slot=0; r->h.params_size=size;
  r->payload_size=size; uint32_t off=wmtr_req_payload_offset(r); r->h.size=off+size;
  memcpy(record+off, params, size); execute(h, record, off+size);
  memcpy(params, h->slots[0].data, size); return h->slots[0].status;
}
int main(void) { @autoreleasepool {
  setenv("WMTR_TEST_STRICT_OBJECTS", "1", 1);
  setenv("WMTR_QUEUE_RECOVERY", "1", 1);
  struct wmtr_host *a=new_host(), *b=new_host(); CHECK(a && b);
  struct unixcall_generic_obj_uint64_ret color={WMTColorSpaceHDR10,0};
  CHECK(call(a,92,&color,sizeof color)==0 && color.ret==42); /* enum, not an object handle */
  struct unixcall_generic_obj_ret pa={0}, pb={0}, oa={0}, ob={0};
  CHECK(call(a,10,&pa,sizeof pa)==0); CHECK(call(a,53,&oa,sizeof oa)==0);
  CHECK(call(b,10,&pb,sizeof pb)==0); CHECK(call(b,53,&ob,sizeof ob)==0); CHECK(alive==2);
  uint64_t pool=pa.ret; CHECK(call(a,1,&pool,8)==0);
  CHECK(alive==1); /* old globals drain b's slot-0 pool as well */
  struct unixcall_generic_obj_uint64_ret q={ob.ret,0}; CHECK(call(b,5,&q,sizeof q)==0 && q.ret==42);
  q.handle=oa.ret; CHECK(call(a,5,&q,sizeof q)==STATUS_INVALID_HANDLE); /* freed with a's pool */
  q.handle=0x365a41f3321aa8ull; int before=dispatched;
  CHECK(call(a,5,&q,sizeof q)==STATUS_INVALID_HANDLE && dispatched==before); /* garbage (STEAMAC-5W) */
  /* A live object the registry does not know (another context's, or made by a call the metadata does
   * not cover, like DispatchData_alloc_init) goes through: refusing it gave DXMT nil libraries. */
  q.handle=ob.ret; before=dispatched; CHECK(call(a,5,&q,sizeof q)==0 && q.ret==42 && dispatched==before+1);
  LifetimeProbe *uncovered=[[LifetimeProbe alloc] init];
  q.handle=(uint64_t)uncovered; CHECK(call(a,5,&q,sizeof q)==0 && q.ret==42);
  [uncovered release];
  pool=pb.ret; CHECK(call(b,1,&pool,8)==0); CHECK(alive==0);
  /* Deterministic worker-versus-pool-drain interleaving: the call's lease survives its owner. */
  CHECK(call(b,10,&pb,sizeof pb)==0); CHECK(call(b,53,&ob,sizeof ob)==0);
  uint64_t borrowed=ob.ret; CHECK(call(b,1,&borrowed,8)==STATUS_INVALID_HANDLE && alive==1);
  struct unixcall_generic_obj_uint64_ret leased_query={ob.ret,0};
  struct object_walk lease={b,(uint8_t *)&leased_query,sizeof leased_query,OBJECT_LEASE,5};
  pthread_mutex_lock(&b->object_lock);
  CHECK(objects_walk(&lease,(void *)&leased_query,0));
  pthread_mutex_unlock(&b->object_lock);
  pool=pb.ret; CHECK(call(b,1,&pool,8)==0); CHECK(alive==1);
  lease.mode=OBJECT_UNLEASE; CHECK(objects_walk(&lease,(void *)&leased_query,0)); CHECK(alive==0);
  struct unixcall_generic_obj_ret owned={0}; CHECK(call(a,4,&owned,sizeof owned)==0);
  uint64_t handle=owned.ret; CHECK(call(a,0,&handle,8)==0); CHECK(call(a,1,&handle,8)==0); CHECK(alive==1);
  CHECK(call(a,1,&handle,8)==0); CHECK(alive==0); before=dispatched;
  CHECK(call(a,1,&handle,8)==STATUS_INVALID_HANDLE && dispatched==before);
  /* Embedded command resources are validated, not merely the receiver. */
  CHECK(call(a,4,&owned,sizeof owned)==0);
  struct { struct unixcall_generic_obj_cmd_noret p; struct wmtcmd_render_settexture c; } cmd={0};
  cmd.p.encoder=owned.ret; cmd.p.cmd_head.ptr=&cmd.c; cmd.c.type=WMTRenderCommandSetFragmentTexture; cmd.c.texture=0xdeadbeef;
  struct object_walk walk={a,(uint8_t *)&cmd,sizeof cmd,OBJECT_VALIDATE,38};
  CHECK(!objects_walk(&walk,(void *)&cmd,0));
  /* DXMT heads every blit, compute and render list with a Nop (dxmt_context.cpp). 1.9.5 refused
   * every blit and compute list: Death's Door drew a black frame with magenta menu arrows. */
  for (uint16_t kind = 36; kind <= 38; kind++) {
    struct { struct unixcall_generic_obj_cmd_noret p; struct wmtcmd_base head; } list={0};
    list.p.encoder=owned.ret; list.p.cmd_head.ptr=&list.head;
    struct object_walk nop={a,(uint8_t *)&list,sizeof list,OBJECT_VALIDATE,kind};
    CHECK(objects_walk(&nop,(void *)&list,0));
  }
  handle=owned.ret; CHECK(call(a,1,&handle,8)==0);
  /* A known but wrong object type is caught at the Objective-C boundary, not a VM abort. */
  CHECK(call(a,4,&owned,sizeof owned)==0);
  struct unixcall_nsstring_getcstring s={.str=owned.ret};
  CHECK(call(a,8,&s,sizeof s)==STATUS_INVALID_PARAMETER && a->faulted);
  destroy_host(a); destroy_host(b);
  CHECK(alive==0); /* context loss also releases caller-owned objects */
  /* A committed real Metal buffer must not reach encoder creation (Metal would abort). */
  a=new_host(); struct unixcall_generic_obj_ret qr={0}; CHECK(call(a,62,&qr,sizeof qr)==0);
  struct unixcall_generic_obj_obj_ret cb={qr.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  [(id<MTLCommandBuffer>)cb.ret commit]; [(id<MTLCommandBuffer>)cb.ret waitUntilCompleted];
  struct unixcall_generic_obj_obj_ret enc={cb.ret,0}; before=dispatched;
  CHECK(call(a,30,&enc,sizeof enc)==STATUS_INVALID_PARAMETER && enc.ret==0 && dispatched==before && a->faulted);
  destroy_host(a);
  /* STEAMAC-ZB: encoders one after another on a buffer, also with another buffer's open in between; one
   * more while the first is open must not reach Metal ("already encoding to this command buffer"). */
  a=new_host(); CHECK(call(a,10,&pa,sizeof pa)==0);
  qr=(struct unixcall_generic_obj_ret){0}; CHECK(call(a,62,&qr,sizeof qr)==0);
  struct unixcall_generic_obj_obj_ret cb2={qr.ret,0};
  cb=(struct unixcall_generic_obj_obj_ret){qr.ret,0};
  CHECK(call(a,11,&cb,sizeof cb)==0 && call(a,11,&cb2,sizeof cb2)==0);
  struct unixcall_generic_obj_obj_ret other={cb2.ret,0}; CHECK(call(a,30,&other,sizeof other)==0 && other.ret);
  for (int i=0; i<3; i++) {
    enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret);
    uint64_t ended=enc.ret; CHECK(call(a,33,&ended,8)==0);
  }
  enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret && !a->faulted);
  enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; before=dispatched;
  CHECK(call(a,30,&enc,sizeof enc)==STATUS_INVALID_PARAMETER && enc.ret==0 && dispatched==before && a->faulted);
  destroy_host(a);
  /* STEAMAC-Z9/ZA: an archive serialized without a path is refused; the client goes on. */
  a=new_host(); CHECK(call(a,4,&owned,sizeof owned)==0);
  struct unixcall_mtlbinaryarchive_serialize ser={.archive=owned.ret}; before=dispatched;
  CHECK(call(a,113,&ser,sizeof ser)==STATUS_INVALID_PARAMETER && dispatched==before && !a->faulted);
  destroy_host(a); CHECK(alive==0);
  /* 1.9.8 silently stopped registering objects at 65536 live handles. An encoder created after
   * that limit still entered the virtual pool, but teardown could not find and end it. Use real
   * objects and a real Metal encoder: before the fix destroy aborts in vpool_pop with
   * "Command encoder released without endEncoding", exactly STEAMAC-6Z/70. */
  a=new_host();
  CHECK(call(a,10,&pa,sizeof pa)==0);
  for (uint32_t i=0; i<WMTR_HANDLE_SLOTS; i++) CHECK(call(a,4,&owned,sizeof owned)==0);
  CHECK(alive==WMTR_HANDLE_SLOTS);
  qr=(struct unixcall_generic_obj_ret){0}; CHECK(call(a,62,&qr,sizeof qr)==0);
  cb=(struct unixcall_generic_obj_obj_ret){qr.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret);
  destroy_host(a);
  CHECK(alive==0);
  /* parsed shaders the client never destroyed are destroyed with it, once; those it destroyed are not */
  a=new_host(); sm50_shader_t shaders[3];
  for (int i=0; i<3; i++) { struct sm50_initialize_params ip={.shader=&shaders[i]}; CHECK(call(a,74,&ip,sizeof ip)==0); }
  struct sm50_destroy_params dp={shaders[1]}; CHECK(call(a,75,&dp,sizeof dp)==0);
  destroy_host(a);
  CHECK(sm50_destroyed[1]==1 && sm50_destroyed[2]==1 && sm50_destroyed[3]==1);
  /* Queue recovery: its state lives exactly as long as the client's queue (a queue at a reused address
   * must not inherit a replacement or sets), holds the sets it re-adds, and has no queue limit.
   * The residency sets are probes: the fake call 137 only records which queue got which set. */
  a = new_host(); CHECK(call(a,10,&pa,sizeof pa)==0);
  struct unixcall_generic_obj_uint64_obj_ret nq = {0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0 && nq.ret);
  id set = [[LifetimeProbe alloc] init];
  struct unixcall_generic_obj_obj_noret add = {nq.ret, (uint64_t)set}; CHECK(call(a,137,&add,sizeof add)==0);
  [set release]; CHECK(alive==1); /* the recovery state holds its own reference */
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == (id)nq.ret); /* no failure: the client's queue */
  qr_failed(a->callbacks, (id)nq.ret, (id)nq.ret, MTLCommandBufferErrorPageFault); /* its completion handler */
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0 && cb.ret && cb.handle==nq.ret);
  id<MTLCommandQueue> repl = [(id<MTLCommandBuffer>)cb.ret commandQueue];
  CHECK(repl && repl != (id)nq.ret && last_set_queue == (uint64_t)repl && last_set == (uint64_t)set);
  /* a late failure of a buffer from the replaced queue does not replace again */
  qr_failed(a->callbacks, (id)nq.ret, (id)nq.ret, MTLCommandBufferErrorAccessRevoked);
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == repl);
  /* The client's last release removes the recovery state and drops its residency sets. */
  pool = pa.ret; CHECK(call(a,1,&pool,8)==0);
  id<MTLCommandQueue> old_queue = [(id)nq.ret retain]; /* kept, so that call 9 can return its address again */
  handle = nq.ret; CHECK(call(a,1,&handle,8)==0);
  CHECK(CFDictionaryGetCount(a->queues) == 0 && alive == 0);
  /* a new queue at that address starts clean */
  next_queue = old_queue;
  nq = (struct unixcall_generic_obj_uint64_obj_ret){0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0 && nq.ret == (uint64_t)old_queue);
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == old_queue);
  struct queue_recovery *qs = (void *)CFDictionaryGetValue(a->queues, old_queue);
  CHECK(qs && qs->current == old_queue && CFArrayGetCount(qs->sets) == 0 && !qs->failed);
  destroy_host(a); /* frees the state of a queue the client never released */
  /* With no Metal-owned references, both queues must die on the last guest release, or at
   * teardown after an exception on the replacement. Unleasing the replacement frees it early. */
  for (int throws = 0; throws <= 1; throws++) {
    a = new_host();
    next_queue = [[QueueProbe alloc] init];
    nq = (struct unixcall_generic_obj_uint64_obj_ret){0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0 && nq.ret);
    qr_failed(a->callbacks, (id)nq.ret, (id)nq.ret, MTLCommandBufferErrorPageFault);
    id replacement = qr_serving(a, (id)nq.ret);
    CHECK(replacement && replacement != (id)nq.ret && alive == 2);
    throwing_queue = throws ? replacement : nil;
    cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0};
    CHECK(call(a,11,&cb,sizeof cb) == (throws ? STATUS_INVALID_PARAMETER : STATUS_SUCCESS) && cb.handle == nq.ret);
    throwing_queue = nil;
    CHECK(alive == 2);
    if (!throws) {
      handle = nq.ret; CHECK(call(a,1,&handle,8)==0);
      CHECK(alive == 0);
    }
    destroy_host(a);
    CHECK(alive == 0);
  }
  /* more than 16 queues recover; at most 3 recoveries per 30 s per client */
  a = new_host(); CHECK(call(a,10,&pa,sizeof pa)==0);
  uint64_t made[20];
  for (int i = 0; i < 20; i++) {
    nq = (struct unixcall_generic_obj_uint64_obj_ret){0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0); made[i] = nq.ret;
  }
  for (int i = 16; i < 20; i++) {
    qr_failed(a->callbacks, (id)made[i], (id)made[i], MTLCommandBufferErrorTimeout);
    cb = (struct unixcall_generic_obj_obj_ret){made[i],0}; CHECK(call(a,11,&cb,sizeof cb)==0);
    id served = [(id<MTLCommandBuffer>)cb.ret commandQueue];
    CHECK(i < 19 ? served != (id)made[i] : served == (id)made[i]);
  }
  a->recoveries[0] = 0; /* make room in the rate window without waiting */
  cb = (struct unixcall_generic_obj_obj_ret){made[19],0};
  CHECK(call(a,11,&cb,sizeof cb)==0 && cb.ret && [(id<MTLCommandBuffer>)cb.ret commandQueue] != (id)made[19]);
  qr_failed(a->callbacks, (id)made[0], (id)made[0], MTLCommandBufferErrorTimeout);
  cb = (struct unixcall_generic_obj_obj_ret){made[0],0};
  CHECK(call(a,11,&cb,sizeof cb)==0 && [(id<MTLCommandBuffer>)cb.ret commandQueue] == (id)made[0]);
  destroy_host(a);
  CHECK(alive==0);
  printf("wmtr_lifetime_test: %s\n", failures ? "FAILED" : "all passed");
  return failures != 0;
} }
