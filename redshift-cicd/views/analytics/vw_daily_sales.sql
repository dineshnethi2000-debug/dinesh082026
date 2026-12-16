CREATE VIEW analytics.vw_daily_sales AS
SELECT
    DATE_TRUNC('day', order_ts) AS sales_date,
    SUM(amount) AS total_amount
FROM analytics.vw_customer_orders
GROUP BY 1
