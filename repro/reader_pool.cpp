// reader_pool.cpp: does a KEEP_LAST reader still work after its history has discarded more samples than its pool holds?
// One process, two participants. The reader does not take. Its instance is filled, then DISCARDS samples with an older
// source timestamp arrive (each one is discarded), then samples with the present time. A working reader holds the newest
// <depth> of those at the end; one that lost its changes still holds the old ones.
// usage: reader_pool <name> <reliable 0|1> <depth> <max_samples> <discards> <older 0|1> <payload bytes> <intraprocess 0|1> <domain>
#if __has_include(<fastdds/config.hpp>)
#include <fastdds/config.hpp>
#define V3 1
#else
#include <fastrtps/config.h>
#define V3 0
#endif
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/subscriber/SampleInfo.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/topic/TopicDataType.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#if V3
#include <fastdds/LibrarySettings.hpp>
#include <fastdds/rtps/transport/UDPv4TransportDescriptor.hpp>
#else
#include <fastdds/rtps/transport/UDPv4TransportDescriptor.h>
#include <fastrtps/xmlparser/XMLProfileManager.h>
#endif
using namespace eprosima::fastdds::dds;
#if V3
namespace rt = eprosima::fastdds::rtps;
using Stamp = eprosima::fastdds::dds::Time_t; using Wait = eprosima::fastdds::dds::Duration_t;
static const auto OK = RETCODE_OK;
#else
namespace rt = eprosima::fastrtps::rtps;
using Stamp = eprosima::fastrtps::Time_t; using Wait = eprosima::fastrtps::Duration_t;
static const auto OK = ReturnCode_t::RETCODE_OK;
#endif
#if !V3 && FASTRTPS_VERSION_MINOR < 14
// 2.6 has no write with a source timestamp: it stamps a sample with Time_t::now() inside write(). This definition takes the
// library's place, and gives the writing thread the time the test wants while it is set.
#define OWN_CLOCK 1
static thread_local int64_t forced = 0;
void eprosima::fastrtps::rtps::Time_t::now(eprosima::fastrtps::rtps::Time_t& t) {
  const int64_t ns = forced ? forced : std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::system_clock::now().time_since_epoch()).count();
  t.seconds(int32_t(ns / 1000000000)); t.nanosec(uint32_t(ns % 1000000000)); }
#else
#define OWN_CLOCK 0
#endif
static uint32_t cap = 0;
static uint32_t put(const void* d, unsigned char* p) {
  auto& s = *static_cast<const std::string*>(d); const unsigned char h[4] = {0, 1, 0, 0};
  memcpy(p, h, 4); memcpy(p + 4, s.c_str(), s.size() + 1); return 5 + s.size(); }
struct Text : TopicDataType {
#if V3
  Text() { set_name("Text"); max_serialized_type_size = cap; is_compute_key_provided = false; }
  bool serialize(const void* const d, rt::SerializedPayload_t& p, DataRepresentationId_t) override { p.length = put(d, p.data); p.encapsulation = CDR_LE; return true; }
  bool deserialize(rt::SerializedPayload_t& p, void* d) override { *static_cast<std::string*>(d) = reinterpret_cast<char*>(p.data + 4); return true; }
  uint32_t calculate_serialized_size(const void* const d, DataRepresentationId_t) override { return 5 + static_cast<const std::string*>(d)->size(); }
  void* create_data() override { return new std::string; }
  void delete_data(void* d) override { delete static_cast<std::string*>(d); }
  bool compute_key(rt::SerializedPayload_t&, rt::InstanceHandle_t&, bool) override { return false; }
  bool compute_key(const void* const, rt::InstanceHandle_t&, bool) override { return false; }
#else
  Text() { setName("Text"); m_typeSize = cap; m_isGetKeyDefined = false; auto_fill_type_object(false); auto_fill_type_information(false); }
  bool serialize(void* d, rt::SerializedPayload_t* p) override { p->length = put(d, p->data); p->encapsulation = CDR_LE; return true; }
  bool deserialize(rt::SerializedPayload_t* p, void* d) override { *static_cast<std::string*>(d) = reinterpret_cast<char*>(p->data + 4); return true; }
  std::function<uint32_t()> getSerializedSizeProvider(void* d) override { return [d] { return uint32_t(5 + static_cast<std::string*>(d)->size()); }; }
#if FASTRTPS_VERSION_MINOR >= 14
  bool serialize(void* d, rt::SerializedPayload_t* p, DataRepresentationId_t) override { return serialize(d, p); }
  std::function<uint32_t()> getSerializedSizeProvider(void* d, DataRepresentationId_t) override { return getSerializedSizeProvider(d); }
#endif
  void* createData() override { return new std::string; }
  void deleteData(void* d) override { delete static_cast<std::string*>(d); }
  bool getKey(void*, rt::InstanceHandle_t*, bool) override { return false; }
#endif
};
static void ms(int n) { std::this_thread::sleep_for(std::chrono::milliseconds(n)); }
int main(int c, char** v) {
  if (c != 10) return 2;
  const std::string name = v[1]; const int reliable = atoi(v[2]), depth = atoi(v[3]), max = atoi(v[4]), discards = atoi(v[5]), older = atoi(v[6]), size = atoi(v[7]), intra = atoi(v[8]), domain = atoi(v[9]);
  cap = size + 64; auto F = DomainParticipantFactory::get_instance();
#if V3
  eprosima::fastdds::LibrarySettings ls; ls.intraprocess_delivery = intra ? eprosima::fastdds::INTRAPROCESS_FULL : eprosima::fastdds::INTRAPROCESS_OFF; F->set_library_settings(ls);
#else
  eprosima::fastrtps::LibrarySettingsAttributes ls; ls.intraprocess_delivery = intra ? eprosima::fastrtps::INTRAPROCESS_FULL : eprosima::fastrtps::INTRAPROCESS_OFF;
  eprosima::fastrtps::xmlparser::XMLProfileManager::library_settings(ls);
#endif
  DomainParticipantQos q; q.transport().use_builtin_transports = false;
  auto u = std::make_shared<eprosima::fastdds::rtps::UDPv4TransportDescriptor>(); u->sendBufferSize = u->receiveBufferSize = 1 << 22; q.transport().user_transports.push_back(u);
  auto wp = F->create_participant(domain, q), rp = F->create_participant(domain, q);
  if (!wp || !rp) { printf("CASE %s: SETUP no participant\n", name.c_str()); return 2; }
  TypeSupport t(new Text); t.register_type(wp); t.register_type(rp);
  DataWriterQos wq = DATAWRITER_QOS_DEFAULT; DataReaderQos rq = DATAREADER_QOS_DEFAULT;
  wq.reliability().kind = RELIABLE_RELIABILITY_QOS; wq.history().depth = 100; wq.data_sharing().off(); wq.publish_mode().kind = ASYNCHRONOUS_PUBLISH_MODE;
  rq.reliability().kind = reliable ? RELIABLE_RELIABILITY_QOS : BEST_EFFORT_RELIABILITY_QOS; rq.history().depth = depth; rq.data_sharing().off();
  auto& l = rq.resource_limits(); l.max_samples = l.max_samples_per_instance = max; l.max_instances = 1; l.allocated_samples = max < 100 ? max : 100;
  auto w = wp->create_publisher(PUBLISHER_QOS_DEFAULT)->create_datawriter(wp->create_topic("reader_pool", "Text", TOPIC_QOS_DEFAULT), wq);
  auto r = rp->create_subscriber(SUBSCRIBER_QOS_DEFAULT)->create_datareader(rp->create_topic("reader_pool", "Text", TOPIC_QOS_DEFAULT), rq);
  PublicationMatchedStatus m; for (int i = 0; i < 200 && (w->get_publication_matched_status(m), m.current_count < 1); ++i) ms(50);
  if (m.current_count < 1) { printf("CASE %s: SETUP no match\n", name.c_str()); return 2; }
  ms(500);
  const int64_t t0 = std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::system_clock::now().time_since_epoch()).count(); int64_t tick = 0; int refused = 0;
  auto send = [&](std::string s, int64_t ns) { s.resize(std::max<size_t>(s.size(), size), ' '); 
#if OWN_CLOCK
    forced = ns; const bool ok = w->write(&s); forced = 0;
#else
    const bool ok = w->write_w_timestamp(&s, HANDLE_NIL, Stamp(int32_t(ns / 1000000000), uint32_t(ns % 1000000000))) == OK;
#endif
    if (!ok) ++refused; };
  bool acked = true; auto settle = [&](int i) { if (reliable) { if (i % 20 == 0) acked = w->wait_for_acknowledgments(Wait(10, 0)) == OK && acked; } else ms(1); };
  for (int i = 0; i < depth; ++i) send("first", t0 + ++tick);
  settle(0); ms(200);
  for (int i = 1; i <= discards && acked; ++i) { send("middle", older ? t0 - 1000000000 + i : t0 + ++tick); settle(i); }
  settle(0); ms(200);
  const int fresh = 40; for (int i = 1; i <= fresh; ++i) { send("fresh " + std::to_string(i) + ";", t0 + 1000000 + i); if (acked) settle(i); }
  if (acked) settle(0);
  ms(300);
  std::string s, last = "nothing"; SampleInfo info; int held = 0, good = 0; bool stamped = true;
  while (r->take_next_sample(&s, &info) == OK) if (info.valid_data) { const int64_t ns = info.source_timestamp.to_ns(); stamped = stamped && ns >= t0 && ns <= t0 + 2000000; ++held; last = s.substr(0, 9); good += s.compare(0, 6, "fresh ") == 0; }
  if (refused) { printf("CASE %s: SETUP %d writes refused\n", name.c_str(), refused); return 2; }
  if (!stamped) { printf("CASE %s: SETUP the source timestamps are not the test's\n", name.c_str()); return 2; }
  const bool works = good == depth && last.find("fresh " + std::to_string(fresh)) == 0 && (acked || !reliable);
  printf("CASE %-22s %s: holds %d samples, %d of them fresh, last '%s', %s\n", name.c_str(), works ? "WORKS" : "DEAD", held, good, last.c_str(), !reliable ? "best effort" : acked ? "acknowledged" : "not acknowledged");
  wp->delete_contained_entities(); rp->delete_contained_entities(); F->delete_participant(wp); F->delete_participant(rp);
  return 0;
}
