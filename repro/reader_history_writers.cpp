// DataReaderHistory alone (patch 0014): the history of a reader whose writers
// come and go. One thread receives the first sample of a new writer, as the
// receiving thread does, with the reader's mutex held; another tells the history
// that a writer has gone, as the discovery thread does. Only functions the
// library itself calls, no ROS, no debugger, no pauses. Input: seconds.
// Without 0014 both change one list of writers at once. A plain run seldom
// shows it, so the sanitizers judge. Exit 0 at the end of the time.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <thread>

#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/subscriber/qos/DataReaderQos.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TopicDataType.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/rtps/RTPSDomain.h>
#include <fastdds/rtps/attributes/ReaderAttributes.h>
#include <fastdds/rtps/attributes/RTPSParticipantAttributes.h>
#include <fastdds/rtps/participant/RTPSParticipant.h>
#include <fastdds/rtps/reader/RTPSReader.h>

#include <fastdds/subscriber/history/DataReaderHistory.hpp>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps::rtps;

class Type : public TopicDataType
{
public:

    Type()
    {
        setName("T");
        m_typeSize = 16;
        m_isGetKeyDefined = false;
    }

    bool serialize(
            void*,
            SerializedPayload_t*) override
    {
        return true;
    }

    bool deserialize(
            SerializedPayload_t*,
            void*) override
    {
        return true;
    }

    std::function<uint32_t()> getSerializedSizeProvider(
            void*) override
    {
        return []() -> uint32_t
               {
                   return 16;
               };
    }

    void* createData() override
    {
        return new char[16];
    }

    void deleteData(
            void* data) override
    {
        delete[] static_cast<char*>(data);
    }

    bool getKey(
            void*,
            InstanceHandle_t*,
            bool) override
    {
        return false;
    }

};

static GUID_t writer(
        int n)
{
    GUID_t guid;
    guid.guidPrefix.value[0] = 1;
    guid.guidPrefix.value[1] = static_cast<octet>(n);
    guid.entityId = 0x00000103;
    return guid;
}

int main(
        int argc,
        char** argv)
{
    const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(argc > 1 ? atoi(argv[1]) : 60);
    const int writers = 64;
    DomainParticipant* domain_participant =
            DomainParticipantFactory::get_instance()->create_participant(77, PARTICIPANT_QOS_DEFAULT);
    TypeSupport type(new Type());
    RTPSParticipantAttributes participant_attributes;
    RTPSParticipant* participant = RTPSDomain::createParticipant(77, participant_attributes);
    if (domain_participant == nullptr || participant == nullptr || type.register_type(domain_participant) != 0)
    {
        printf("no participant\n");
        return 2;
    }
    Topic* topic = domain_participant->create_topic("t", "T", TOPIC_QOS_DEFAULT);
    DataReaderQos qos;
    unsigned long rounds = 0;
    while (std::chrono::steady_clock::now() < end)
    {
        detail::DataReaderHistory history(type, *topic, qos);
        ReaderAttributes reader_attributes;
        RTPSReader* reader = RTPSDomain::createRTPSReader(participant, reader_attributes, &history, nullptr);
        if (reader == nullptr)
        {
            printf("no reader\n");
            return 2;
        }
        std::atomic<bool> done{false};
        std::thread discovery([&]()
                {
                    for (int n = 0; !done; ++n)
                    {
                        history.writer_not_alive(writer(n % writers));
                    }
                });
        for (int n = 0; n < writers; ++n)
        {
            std::lock_guard<eprosima::fastrtps::RecursiveTimedMutex> guard(reader->getMutex());
            CacheChange_t* change = nullptr;
            if (!reader->reserveCache(&change, 16))
            {
                printf("no change\n");
                _Exit(2);
            }
            change->kind = eprosima::fastrtps::rtps::ALIVE;
            change->writerGUID = writer(n);
            change->sequenceNumber = SequenceNumber_t(0, 1);
            change->serializedPayload.length = 16;
            if (history.received_change(change, 0))
            {
                history.update_instance_nts(change);
            }
            else
            {
                reader->releaseCache(change);
            }
        }
        done = true;
        discovery.join();
        RTPSDomain::removeRTPSReader(reader);
        ++rounds;
    }
    printf("rounds %lu of %d writers\n", rounds, writers);
    fflush(stdout);
    _Exit(0);
}
