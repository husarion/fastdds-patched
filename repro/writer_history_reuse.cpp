// WriterHistory alone (patch 0013): one RTPS writer without a reader, and
// threads that do with its history what the security handshakes with several
// remote participants do with theirs: each adds a change, then takes its own
// change out by its sequence number and adds it again. Public functions only,
// no ROS, no debugger, no pauses. Input: seconds.
// remove_change_and_reuse() must give a thread its own change back. Another
// one, or none, is the bug of 0013, and so is a crash: a stale iterator damages
// the heap. Exit 0 without a hit, 1 with one.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <thread>
#include <vector>

#include <fastdds/rtps/RTPSDomain.h>
#include <fastdds/rtps/attributes/HistoryAttributes.h>
#include <fastdds/rtps/attributes/RTPSParticipantAttributes.h>
#include <fastdds/rtps/attributes/WriterAttributes.h>
#include <fastdds/rtps/history/WriterHistory.h>
#include <fastdds/rtps/participant/RTPSParticipant.h>
#include <fastdds/rtps/writer/RTPSWriter.h>

using namespace eprosima::fastrtps::rtps;

int main(
        int argc,
        char** argv)
{
    const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(argc > 1 ? atoi(argv[1]) : 60);
    RTPSParticipantAttributes participant_attributes;
    RTPSParticipant* participant = RTPSDomain::createParticipant(77, participant_attributes);
    if (participant == nullptr)
    {
        printf("no participant\n");
        return 2;
    }
    HistoryAttributes history_attributes;
    history_attributes.payloadMaxSize = 64;
    history_attributes.initialReservedCaches = 10;
    history_attributes.maximumReservedCaches = 0;
    WriterHistory history(history_attributes);
    WriterAttributes writer_attributes;
    writer_attributes.endpoint.reliabilityKind = BEST_EFFORT;
    RTPSWriter* writer = RTPSDomain::createRTPSWriter(participant, writer_attributes, &history);
    if (writer == nullptr)
    {
        printf("no writer\n");
        return 2;
    }

    std::atomic<unsigned long> rounds{0}, other{0}, none{0};
    std::vector<std::thread> threads;
    for (int i = 0; i < 6; ++i)
    {
        threads.emplace_back([&]()
                {
                    CacheChange_t* mine = nullptr;
                    while (std::chrono::steady_clock::now() < end)
                    {
                        if (mine == nullptr)
                        {
                            mine = writer->new_change([]() -> uint32_t
                            {
                                return 32;
                            }, ALIVE);
                        }
                        if (mine == nullptr || !history.add_change(mine))
                        {
                            printf("cannot add a change\n");
                            _Exit(2);
                        }
                        CacheChange_t* back = history.remove_change_and_reuse(mine->sequenceNumber);
                        ++rounds;
                        if (back == nullptr)
                        {
                            ++none;
                        }
                        else if (back != mine)
                        {
                            ++other;
                        }
                        mine = back;
                    }
                });
    }
    std::thread report([&]()
            {
                // printed as it goes, since a run without 0013 seldom lives to its end
                while (std::chrono::steady_clock::now() < end)
                {
                    std::this_thread::sleep_for(std::chrono::milliseconds(10));
                    if (other + none > 0)
                    {
                        printf("rounds %lu, another change %lu, none %lu\n", rounds.load(), other.load(), none.load());
                        fflush(stdout);
                    }
                }
            });
    for (auto& t : threads)
    {
        t.join();
    }
    report.join();
    printf("rounds %lu, another change %lu, none %lu\n", rounds.load(), other.load(), none.load());
    fflush(stdout);
    const bool hit = other + none > 0;
    if (!hit)
    {
        RTPSDomain::removeRTPSWriter(writer);
        RTPSDomain::removeRTPSParticipant(participant);
    }
    _Exit(hit ? 1 : 0);
}
