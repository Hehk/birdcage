CREATE UNIQUE INDEX events_client_message_id
ON events (json_extract(data, '$.payload.client_message_id'))
WHERE json_extract(data, '$.kind') IN ('UserReceived', 'DirectSubmitted')
  AND json_extract(data, '$.payload.client_message_id') IS NOT NULL;
