package com.utility.usage.messaging;

import com.utility.usage.events.EventJson;
import com.utility.usage.events.Topics;
import com.utility.usage.service.UsageService;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.stereotype.Component;

/**
 * The message-driven bean of 2013, modernised (Overview lesson A8). Spring's listener container polls Kafka on three
 * threads (spring.kafka.listener.concurrency) and calls {@link #onEvent} once per event, in partition order.
 *
 * <p>Kept thin on purpose: read the JSON, hand it to the transactional service, return. When this method returns,
 * the container commits the event's offset (ack-mode record). When it throws, the event is NOT committed, and the
 * container's error handler decides what happens next. Spring's default handler retries an event up to 9 more times
 * and then logs it and moves on; Stage 5 replaces that with retries plus a dead-letter topic.
 *
 * <p>Never catch an exception here and carry on: the offset would be committed and the event lost (Stage 5 shows it).
 */
@Component
public class ReadingsStoredListener {

    private final EventJson json;
    private final UsageService usage;

    public ReadingsStoredListener(EventJson json, UsageService usage) {
        this.json = json;
        this.usage = usage;
    }

    // topics: what to subscribe to. The group comes from spring.kafka.consumer.group-id (usage-service).
    @KafkaListener(topics = Topics.READINGS_STORED)
    public void onEvent(ConsumerRecord<String, String> record) {    // the whole record: key, value, partition, offset
        usage.apply(json.readReadingsStored(record.value()));       // a transaction of its own; commits before return
    }
}
