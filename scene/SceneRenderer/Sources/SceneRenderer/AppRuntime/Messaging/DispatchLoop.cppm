module;

#include <rstd/macro.hpp>
export module sr.message_loop;
import sr.core;
import rstd.log;
import rstd.cppstd;

export namespace sr::msgloop
{

template<class T>
class MessageLoop : NoCopy {
    // The bundled unbounded channel retains every consumed block of 31 messages.
    struct Queue {
        std::mutex              mutex;
        std::condition_variable ready;
        std::queue<T>           messages;
        bool                    closed { false };
    };

public:
    struct Sender {
        std::shared_ptr<Queue> queue;

        bool send(T message) const {
            {
                std::scoped_lock lock(queue->mutex);
                if (queue->closed) return false;
                queue->messages.push(std::move(message));
            }
            queue->ready.notify_one();
            return true;
        }
    };

    explicit MessageLoop(std::string name): m_name(std::move(name)) {}
    ~MessageLoop() { stop(); }

    Sender sender() const { return { m_queue }; }
    const std::string& name() const noexcept { return m_name; }

    template<class F>
    void start(F&& on_message) {
        if (m_thread.joinable()) return;
        m_thread = std::thread([queue = m_queue, name = m_name, fn = std::forward<F>(on_message)]() mutable {
            rstd_info("{} loop started", name);
            while (true) {
                std::unique_lock lock(queue->mutex);
                queue->ready.wait(lock, [&] { return queue->closed || !queue->messages.empty(); });
                if (queue->messages.empty()) break;
                auto message = std::move(queue->messages.front());
                queue->messages.pop();
                lock.unlock();
                fn(std::move(message));
            }
            rstd_info("{} loop stopped", name);
        });
    }

    // Drain accepted work and reject late sends, including from existing sender copies.
    void stop() {
        {
            std::scoped_lock lock(m_queue->mutex);
            m_queue->closed = true;
        }
        m_queue->ready.notify_one();
        if (! m_thread.joinable()) return;
        if (std::this_thread::get_id() == m_thread.get_id()) {
            m_thread.detach();
        } else {
            m_thread.join();
        }
    }

private:
    std::string            m_name;
    std::shared_ptr<Queue> m_queue = std::make_shared<Queue>();
    std::thread            m_thread;
};

} // namespace sr::msgloop
