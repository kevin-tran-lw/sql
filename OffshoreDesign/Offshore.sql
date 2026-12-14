SELECT * FROM OFFSHORE_DESIGN_ORDER_HDR where po = '044638' ORDER BY createdAt DESC;
SELECT * FROM OFFSHORE_DESIGN_ORDER_DTL where po = '044638' ORDER BY PO DESC;
SELECT * FROM CRCDATA.DBO.PO11 WHERE PO_NUMB = '044638';
SELECT * FROM CRCDATA.DBO.PO10 WHERE PO_NUMB = '044638';
SELECT * FROM OFFSHORE_DESIGN_SAMPLE_REQUEST WHERE designId = 'EMBS19069005 ' ORDER BY createdAt DESC;
SELECT * from DESIGN_ORDERS ORDER BY ID DESC;
SELECT * FROM DESIGN_ORDER_STATUS;
select * from DESIGN_ORDERS_TYPE
SELECT * FROM OFFSHORE_ISSUE_REASON;
SELECT * FROM OFFSHORE_DESIGN_TIMELINE ORDER BY createdAt DESC;
SELECT * FROM OFFSHORE_DESIGN_MESSAGE_TYPES;
SELECT * FROM OFFSHORE_DESIGN_STATUS;
SELECT * FROM OFFSHORE_DESIGN_STATUS_TIMELINE ORDER BY ID DESC, createdAt DESC;
SELECT * FROM OFFSHORE_DESIGN_VENDOR_USER;
SELECT * FROM OFFSHORE_DESIGN_QUOTE_REQUEST ORDER BY quoteRequestId DESC;
SELECT * FROM OFFSHORE_DESIGN_QUOTE_REQUEST_STATUS ORDER BY id ASC;
SELECT * FROM OFFSHORE_DESIGN_PRICE ORDER BY priceBucketID DESC, qty DESC;
SELECT * FROM OFFSHORE_DESIGN_PRICE_MAP ORDER BY priceBucketID DESC
SELECT * FROM OFFSHORE_DESIGN_PRICE_RESTRICTIONS;
SELECT * FROM OFFSHORE_ORDER_PENDING_SUBMISSION ORDER BY createdAt DESC;
SELECT * FROM OFFSHORE_DESIGN_VENDOR_SHIPMENTS;
SELECT * FROM OFFSHORE_DESIGN_VENDOR_FILES ORDER BY uploadedAt desc;
SELECT * FROM OFFSHORE_DESIGN_VENDOR_FILE_TYPE;
SELECT * from OFFSHORE_APPROVED_METHOD_PRICING
SELECT * FROM OFFSHORE_ART_PRODUCTION_REQUEST WHERE designid = 'TPTSUTA00001'
SELECT * FROM OFFSHORE_DESIGN_TREATMENT_CHARGES;
SELECT * FROM OFFSHORE_ART_PRODUCTION_TIMELINE;
SELECT * FROM OFFSHORE_ART_PRODUCTION_TIMELINE_TYPES;
SELECT * FROM OFFSHORE_ART_PRODUCTION_TIMELINE_FILES;
SELECT * FROM OFFSHORE_PRE_PRODUCTION_REQUEST;
SELECT * from DESIGN_ORDERS ORDER BY ID DESC;
SELECT * FROM DESIGN_ORDER_DTL ORDER BY ID DESC;
SELECT * FROM DESIGN_ORDERS_TYPE;
SELECT * FROM DESIGN_ORDER_STATUS;
SELECT * FROM ORDER_dESIGNS WHERE id = 'CHEL07337002'
SELECT * FROM ORDER_DESIGNS WHERE id = 'EMBSY1200002'
SELECT * FROM ORDER_HDR;
SELECT FabricComposition,* from stylemaster..style WHERE StyleNum = ''
SELECT * FROM FabricMaster;
SELECT * FROM STYLE;
SELECT * FROM TreatmentMaster;
SELECT TOP 1 * FROM CRCDATA.DBO.PO10 WHERE PO_NUMB = '044283'
SELECT  * FROM CRCDATA.DBO.PO11 WHERE ITEM_NUMB = 'CHEL10973001 '
SELECT  * FROM CRCDATA.DBO.PO11 WHERE PO_NUMB = '044369'
SELECT * FROM crcdata..dashboard_user a  WHERE a.email = 'vivian.leung@levelwear.com'

-- SELECT view_design_order, view_design_sample, approve_quote, create_design_order, create_design_sample, * 
-- FROM CRCDATA..DASHBOARD_USER WHERE email = 'kevin.tran@levelwear.com'

-- SELECT view_design_order, view_design_sample, approve_quote, create_design_order, create_design_sample, * 
-- FROM CRCDATA..DASHBOARD_USER WHERE email = 'nancy.hao@levelwear.com'

-- SELECT view_design_order, view_design_sample, approve_quote, create_design_order, create_design_sample,* 
-- FROM CRCDATA..DASHBOARD_USER WHERE email = 'vivian.leung@levelwear.com'

-- SELECT view_design_order, view_design_sample, approve_quote, create_design_order, create_design_sample, * 
-- FROM CRCDATA..DASHBOARD_USER WHERE email = 'tderooy@levelwear.com'

-- SELECT view_design_order, view_design_sample, approve_quote, create_design_order,create_design_sample, * 
-- FROM CRCDATA..DASHBOARD_USER WHERE email = 'djarzylo@levelwear.com'

-- UPDATE a 
-- SET a.view_design_order = 1, a.view_design_sample = 1, a.approve_quote = 1, a.create_design_order = 1, a.create_design_sample = 1
-- FROM crcdata..DASHBOARD_USER a 
-- WHERE a.email = 'kevin.tran@levelwear.com'

-- UPDATE a 
-- SET a.view_design_order = 1, a.view_design_sample = 1, a.approve_quote = 1, a.create_design_order = 1, a.create_design_sample = 1
-- FROM crcdata..DASHBOARD_USER a 
-- WHERE a.email = 'nancy.hao@levelwear.com'

-- UPDATE a 
-- SET a.view_design_order = 1, a.view_design_sample = 1, a.approve_quote = 1, a.create_design_order = 0, a.create_design_sample = 0
-- FROM crcdata..DASHBOARD_USER a 
-- WHERE a.email = 'vivian.leung@levelwear.com'

-- UPDATE a 
-- SET a.view_design_order = 1, a.view_design_sample = 1, a.approve_quote = 0, a.create_design_order = 1, a.create_design_sample = 1
-- FROM crcdata..DASHBOARD_USER a 
-- WHERE a.email = 'tderooy@levelwear.com'

-- UPDATE a 
-- SET a.view_design_order = 1, a.view_design_sample = 1, a.approve_quote = 0, a.create_design_order = 1, a.create_design_sample = 1
-- FROM crcdata..DASHBOARD_USER a 
-- WHERE a.email = 'djarzylo@levelwear.com'

