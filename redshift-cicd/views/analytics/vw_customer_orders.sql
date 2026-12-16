CREATE VIEW analytics.vw_customer_orders AS
SELECT
    o.order_id,
    o.customer_id,
    o.order_ts,
    o.amount
FROM sales.orders AS o
