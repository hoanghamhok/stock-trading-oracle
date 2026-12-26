-- Tham số nghiệp vụ. Đổi biểu phí thì sửa ở đây, không sửa code.
create table app_param (
    name  varchar2(30) primary key,
    value number       not null,
    note  varchar2(200)
);
insert into app_param values ('BUY_FEE',    0.0015, 'Phí môi giới bên mua');
insert into app_param values ('SELL_FEE',   0.0015, 'Phí môi giới bên bán');
insert into app_param values ('SELL_TAX',   0.001,  'Thuế thu nhập khi bán');
insert into app_param values ('PRICE_BAND', 0.07,   'Biên độ giá trong ngày');
insert into app_param values ('LOT_SIZE',   100,    'Lô chẵn');
insert into app_param values ('SETTLE_DAYS',2,      'Số ngày làm việc từ khớp lệnh đến thanh toán');

create table holiday (holiday_date date primary key, name varchar2(100) not null);
insert into holiday values (date '2027-01-01', 'Tết Dương lịch');

-- Đồng hồ thị trường: luôn chỉ có một dòng
create table market_clock (
    id         number(1)    default 1 primary key check (id = 1),
    trade_date date         not null,
    phase      varchar2(10) not null check (phase in ('OPEN','ATC','CLOSED'))
);

create table account (
    account_id number generated always as identity primary key,
    account_no varchar2(10)  not null unique,
    full_name  varchar2(100) not null,
    status     varchar2(10)  default 'ACTIVE' not null check (status in ('ACTIVE','LOCKED'))
);

-- Dòng cash_account còn là "ổ khoá" của cả tài khoản: muốn đổi tiền hay chứng khoán đều phải khoá dòng này trước
create table cash_account (
    account_id number primary key references account,
    balance    number(18) default 0 not null,
    held       number(18) default 0 not null,        -- phong toả cho lệnh mua đang chờ
    constraint ck_cash check (held >= 0 and balance >= held)
);

create table stock (
    symbol       varchar2(10)  primary key,
    company_name varchar2(200) not null,
    status       varchar2(10)  default 'ACTIVE' not null check (status in ('ACTIVE','HALTED'))
);

create table stock_price (
    trade_date  date         not null,
    symbol      varchar2(10) not null references stock,
    ref_price   number(12)   not null,
    ceil_price  number(12)   not null,
    floor_price number(12)   not null,
    close_price number(12),
    constraint pk_stock_price primary key (symbol, trade_date)
);

create table holding (
    account_id number       not null references account,
    symbol     varchar2(10) not null references stock,
    quantity   number(12)   default 0 not null,      -- đã về tài khoản, bán được
    held       number(12)   default 0 not null,      -- phong toả cho lệnh bán đang chờ
    constraint pk_holding primary key (account_id, symbol),
    constraint ck_holding check (held >= 0 and quantity >= held)
);

create table orders (
    order_id    number generated always as identity primary key,   -- tăng dần, dùng làm thứ tự thời gian
    client_ref  varchar2(40)  not null unique,                      -- chống gửi trùng khi client gửi lại
    account_id  number        not null references account,
    symbol      varchar2(10)  not null references stock,
    trade_date  date          not null,
    side        char(1)       not null check (side in ('B','S')),
    order_type  varchar2(3)   not null check (order_type in ('LO','ATC')),
    price       number(12)    not null,                             -- lệnh ATC: giá trần (mua) hoặc sàn (bán)
    quantity    number(12)    not null check (quantity > 0),
    filled      number(12)    default 0 not null,
    hold_amount number(18)    default 0 not null,                   -- tiền còn phong toả cho lệnh mua này
    status      varchar2(10)  default 'OPEN' not null check (status in ('OPEN','FILLED','CANCELLED','EXPIRED')),
    entered_at  timestamp     default systimestamp at time zone 'Asia/Ho_Chi_Minh' not null,
    constraint ck_filled check (filled between 0 and quantity)
);
-- Sổ lệnh chỉ quan tâm lệnh đang mở. Oracle bỏ một dòng khỏi index khi MỌI cột của index đều NULL,
-- nên cả ba cột đều là cột ảo, NULL khi lệnh đã xong. Nhờ vậy index chỉ chứa lệnh đang mở và luôn nhỏ.
alter table orders add (
    open_symbol generated always as (case when status = 'OPEN' then symbol end) virtual,
    open_side   generated always as (case when status = 'OPEN' then side end) virtual,
    open_price  generated always as (case when status = 'OPEN' then price end) virtual
);
create index ix_orders_book on orders (open_symbol, open_side, open_price);
create index ix_orders_account on orders (account_id, trade_date);

create table trade (
    trade_id      number generated always as identity primary key,
    trade_date    date         not null,
    symbol        varchar2(10) not null references stock,
    buy_order_id  number       not null references orders,
    sell_order_id number       not null references orders,
    price         number(12)   not null,
    quantity      number(12)   not null check (quantity > 0),
    buy_fee       number(18)   not null,
    sell_fee      number(18)   not null,
    sell_tax      number(18)   not null,
    matched_at    timestamp    default systimestamp at time zone 'Asia/Ho_Chi_Minh' not null
);
create index ix_trade_symbol on trade (symbol, trade_date);
create index ix_trade_buy    on trade (buy_order_id);
create index ix_trade_sell   on trade (sell_order_id);

-- Tiền bán và chứng khoán mua đang chờ về
create table settlement (
    settlement_id number generated always as identity primary key,
    trade_id      number       not null references trade,
    account_id    number       not null references account,
    kind          varchar2(5)  not null check (kind in ('CASH','STOCK')),
    symbol        varchar2(10) not null,
    amount        number(18)   not null check (amount > 0),        -- số tiền hoặc số cổ phiếu
    settle_date   date         not null,
    status        varchar2(7)  default 'PENDING' not null check (status in ('PENDING','DONE'))
);
create index ix_settlement_due on settlement (status, settle_date);
create index ix_settlement_account on settlement (account_id, status);

-- Sổ cái: chỉ thêm, không sửa. Cộng dồn sổ cái phải ra đúng số dư.
create table cash_ledger (
    entry_id   number generated always as identity primary key,
    account_id number        not null references account,
    amount     number(18)    not null,
    reason     varchar2(20)  not null,
    ref_id     number,
    trade_date date          not null,
    created_at timestamp     default systimestamp at time zone 'Asia/Ho_Chi_Minh' not null
);
create index ix_cash_ledger on cash_ledger (account_id);

create table stock_ledger (
    entry_id   number generated always as identity primary key,
    account_id number        not null references account,
    symbol     varchar2(10)  not null references stock,
    quantity   number(12)    not null,
    reason     varchar2(20)  not null,
    ref_id     number,
    trade_date date          not null,
    created_at timestamp     default systimestamp at time zone 'Asia/Ho_Chi_Minh' not null
);
create index ix_stock_ledger on stock_ledger (account_id, symbol);

create table error_log (
    log_id     number generated always as identity primary key,
    module     varchar2(60)   not null,
    message    varchar2(4000) not null,
    detail     varchar2(4000),
    created_at timestamp default systimestamp at time zone 'Asia/Ho_Chi_Minh' not null
);
