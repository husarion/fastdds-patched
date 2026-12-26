// The class behind in-process delivery alone (RefCountedPointer.hpp of Fast DDS),
// with no DDS, no ROS and no debugger: threads take references to an object as a
// writer does, one thread deletes it as a participant does. Input: seconds.
// A reference that says yes on an object that deactivate() has already released
// is the bug of patch 0011. The object is only marked, never freed, so a hit is
// counted and the run goes on. Exit 0 without a hit, 1 with one.
#include HEADER

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <thread>
#include <vector>

using namespace eprosima::NS;

struct Reader
{
    std::atomic<bool> freed{false};
    std::shared_ptr<RefCountedPointer<Reader>> local = std::make_shared<RefCountedPointer<Reader>>(this);
};

int main(
        int argc,
        char** argv)
{
    const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(argc > 1 ? atoi(argv[1]) : 60);
    const int writers = 8;
    unsigned long rounds = 0, hits = 0;
    while (std::chrono::steady_clock::now() < end)
    {
        Reader reader;
        std::atomic<int> ready{0};
        std::atomic<unsigned long> bad{0};
        std::vector<std::thread> threads;
        for (int i = 0; i < writers; ++i)
        {
            threads.emplace_back([&]()
                    {
                        std::shared_ptr<RefCountedPointer<Reader>> local = reader.local;
                        ++ready;
                        for (;;)
                        {
                            RefCountedPointer<Reader>::Instance instance(local);
                            if (!instance)
                            {
                                return;
                            }
                            if (instance->freed.load(std::memory_order_relaxed))
                            {
                                ++bad;
                            }
                        }
                    });
        }
        while (ready < writers)
        {
            std::this_thread::yield();
        }
        std::this_thread::sleep_for(std::chrono::microseconds(rounds % 50));
        reader.local->deactivate();
        reader.freed.store(true, std::memory_order_relaxed);
        for (auto& thread : threads)
        {
            thread.join();
        }
        ++rounds;
        hits += bad > 0;
    }
    std::printf("rounds %lu, rounds with a reference to a deleted reader %lu\n", rounds, hits);
    return hits > 0;
}
