// Captured from MySQL 8.0 (EXPLAIN FORMAT=JSON) on the Docker test server.
enum PlanFixtures {
    static let const = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "1.00"
  },
  "table": {
   "table_name": "orders",
   "access_type": "const",
   "possible_keys": [
    "PRIMARY"
   ],
   "key": "PRIMARY",
   "used_key_parts": [
    "id"
   ],
   "key_length": "8",
   "ref": [
    "const"
   ],
   "rows_examined_per_scan": 1,
   "rows_produced_per_join": 1,
   "filtered": "100.00",
   "cost_info": {
    "read_cost": "0.00",
    "eval_cost": "0.10",
    "prefix_cost": "0.00",
    "data_read_per_join": "48"
   },
   "used_columns": [
    "id",
    "customer_id",
    "product_id",
    "quantity",
    "status",
    "note",
    "placed_at"
   ]
  }
 }
}
"""#
    static let range = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "61.74"
  },
  "table": {
   "table_name": "orders",
   "access_type": "range",
   "possible_keys": [
    "idx_orders_customer"
   ],
   "key": "idx_orders_customer",
   "used_key_parts": [
    "customer_id"
   ],
   "key_length": "8",
   "rows_examined_per_scan": 300,
   "rows_produced_per_join": 300,
   "filtered": "100.00",
   "using_index": true,
   "cost_info": {
    "read_cost": "31.74",
    "eval_cost": "30.00",
    "prefix_cost": "61.74",
    "data_read_per_join": "14K"
   },
   "used_columns": [
    "id",
    "customer_id"
   ],
   "attached_condition": "(`dataarm_shop`.`orders`.`customer_id` between 5 and 9)"
  }
 }
}
"""#
    static let fullscan = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "31015.01"
  },
  "table": {
   "table_name": "orders",
   "access_type": "ALL",
   "rows_examined_per_scan": 299107,
   "rows_produced_per_join": 74776,
   "filtered": "25.00",
   "cost_info": {
    "read_cost": "23537.33",
    "eval_cost": "7477.68",
    "prefix_cost": "31015.01",
    "data_read_per_join": "3M"
   },
   "used_columns": [
    "id",
    "customer_id",
    "product_id",
    "quantity",
    "status",
    "note",
    "placed_at"
   ],
   "attached_condition": "(`dataarm_shop`.`orders`.`status` = 'PAID')"
  }
 }
}
"""#
    static let covering = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "7.14"
  },
  "table": {
   "table_name": "orders",
   "access_type": "ref",
   "possible_keys": [
    "idx_orders_customer"
   ],
   "key": "idx_orders_customer",
   "used_key_parts": [
    "customer_id"
   ],
   "key_length": "8",
   "ref": [
    "const"
   ],
   "rows_examined_per_scan": 60,
   "rows_produced_per_join": 60,
   "filtered": "100.00",
   "using_index": true,
   "cost_info": {
    "read_cost": "1.14",
    "eval_cost": "6.00",
    "prefix_cost": "7.14",
    "data_read_per_join": "2K"
   },
   "used_columns": [
    "customer_id",
    "placed_at"
   ]
  }
 }
}
"""#
    static let join = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "260.31"
  },
  "ordering_operation": {
   "using_temporary_table": true,
   "using_filesort": true,
   "cost_info": {
    "sort_cost": "99.00"
   },
   "nested_loop": [
    {
     "table": {
      "table_name": "o",
      "access_type": "range",
      "possible_keys": [
       "PRIMARY",
       "idx_orders_customer",
       "fk_orders_product"
      ],
      "key": "PRIMARY",
      "used_key_parts": [
       "id"
      ],
      "key_length": "8",
      "rows_examined_per_scan": 99,
      "rows_produced_per_join": 99,
      "filtered": "100.00",
      "cost_info": {
       "read_cost": "10.83",
       "eval_cost": "9.90",
       "prefix_cost": "20.73",
       "data_read_per_join": "4K"
      },
      "used_columns": [
       "id",
       "customer_id",
       "product_id"
      ],
      "attached_condition": "(`dataarm_shop`.`o`.`id` < 100)"
     }
    },
    {
     "table": {
      "table_name": "p",
      "access_type": "eq_ref",
      "possible_keys": [
       "PRIMARY"
      ],
      "key": "PRIMARY",
      "used_key_parts": [
       "id"
      ],
      "key_length": "4",
      "ref": [
       "dataarm_shop.o.product_id"
      ],
      "rows_examined_per_scan": 1,
      "rows_produced_per_join": 99,
      "filtered": "100.00",
      "using_index": true,
      "cost_info": {
       "read_cost": "24.75",
       "eval_cost": "9.90",
       "prefix_cost": "55.38",
       "data_read_per_join": "112K"
      },
      "used_columns": [
       "id"
      ]
     }
    },
    {
     "table": {
      "table_name": "c",
      "access_type": "eq_ref",
      "possible_keys": [
       "PRIMARY"
      ],
      "key": "PRIMARY",
      "used_key_parts": [
       "id"
      ],
      "key_length": "8",
      "ref": [
       "dataarm_shop.o.customer_id"
      ],
      "rows_examined_per_scan": 1,
      "rows_produced_per_join": 99,
      "filtered": "100.00",
      "using_index": true,
      "cost_info": {
       "read_cost": "96.03",
       "eval_cost": "9.90",
       "prefix_cost": "161.31",
       "data_read_per_join": "200K"
      },
      "used_columns": [
       "id"
      ]
     }
    }
   ]
  }
 }
}
"""#
    static let groupby = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "31015.01"
  },
  "ordering_operation": {
   "using_filesort": true,
   "grouping_operation": {
    "using_temporary_table": true,
    "using_filesort": false,
    "table": {
     "table_name": "orders",
     "access_type": "ALL",
     "rows_examined_per_scan": 299107,
     "rows_produced_per_join": 299107,
     "filtered": "100.00",
     "cost_info": {
      "read_cost": "1104.31",
      "eval_cost": "29910.70",
      "prefix_cost": "31015.01",
      "data_read_per_join": "13M"
     },
     "used_columns": [
      "id",
      "status"
     ]
    }
   }
  }
 }
}
"""#
    static let orderidx = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "31015.01"
  },
  "ordering_operation": {
   "using_filesort": false,
   "table": {
    "table_name": "orders",
    "access_type": "index",
    "key": "PRIMARY",
    "used_key_parts": [
     "id"
    ],
    "key_length": "8",
    "rows_examined_per_scan": 10,
    "rows_produced_per_join": 299107,
    "filtered": "100.00",
    "cost_info": {
     "read_cost": "1104.31",
     "eval_cost": "29910.70",
     "prefix_cost": "31015.01",
     "data_read_per_join": "13M"
    },
    "used_columns": [
     "id",
     "customer_id",
     "product_id",
     "quantity",
     "status",
     "note",
     "placed_at"
    ]
   }
  }
 }
}
"""#
    static let derived = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "33652.04"
  },
  "table": {
   "table_name": "t",
   "access_type": "ALL",
   "rows_examined_per_scan": 299107,
   "rows_produced_per_join": 299107,
   "filtered": "100.00",
   "cost_info": {
    "read_cost": "3741.34",
    "eval_cost": "29910.70",
    "prefix_cost": "33652.04",
    "data_read_per_join": "6M"
   },
   "used_columns": [
    "customer_id",
    "n"
   ],
   "materialized_from_subquery": {
    "using_temporary_table": true,
    "dependent": false,
    "cacheable": true,
    "query_block": {
     "select_id": 2,
     "cost_info": {
      "query_cost": "31015.01"
     },
     "grouping_operation": {
      "using_filesort": false,
      "table": {
       "table_name": "orders",
       "access_type": "index",
       "possible_keys": [
        "idx_orders_customer"
       ],
       "key": "idx_orders_customer",
       "used_key_parts": [
        "customer_id",
        "placed_at"
       ],
       "key_length": "12",
       "rows_examined_per_scan": 299107,
       "rows_produced_per_join": 299107,
       "filtered": "100.00",
       "using_index": true,
       "cost_info": {
        "read_cost": "1104.31",
        "eval_cost": "29910.70",
        "prefix_cost": "31015.01",
        "data_read_per_join": "13M"
       },
       "used_columns": [
        "id",
        "customer_id"
       ]
      }
     }
    }
   }
  }
 }
}
"""#
    static let depsub = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "41990.06"
  },
  "nested_loop": [
   {
    "table": {
     "table_name": "c",
     "access_type": "ALL",
     "possible_keys": [
      "PRIMARY"
     ],
     "rows_examined_per_scan": 4898,
     "rows_produced_per_join": 4898,
     "filtered": "100.00",
     "cost_info": {
      "read_cost": "25.22",
      "eval_cost": "489.80",
      "prefix_cost": "515.02",
      "data_read_per_join": "9M"
     },
     "used_columns": [
      "id",
      "email",
      "full_name",
      "country",
      "created_at"
     ]
    }
   },
   {
    "table": {
     "table_name": "<subquery2>",
     "access_type": "eq_ref",
     "key": "<auto_distinct_key>",
     "key_length": "8",
     "ref": [
      "dataarm_shop.c.id"
     ],
     "rows_examined_per_scan": 1,
     "materialized_from_subquery": {
      "using_temporary_table": true,
      "query_block": {
       "table": {
        "table_name": "o",
        "access_type": "ALL",
        "possible_keys": [
         "idx_orders_customer"
        ],
        "rows_examined_per_scan": 299107,
        "rows_produced_per_join": 99692,
        "filtered": "33.33",
        "cost_info": {
         "read_cost": "21045.77",
         "eval_cost": "9969.24",
         "prefix_cost": "31015.01",
         "data_read_per_join": "4M"
        },
        "used_columns": [
         "customer_id",
         "quantity"
        ],
        "attached_condition": "(`dataarm_shop`.`o`.`quantity` > 5)"
       }
      }
     }
    }
   }
  ]
 }
}
"""#
    static let union = #"""
{
 "query_block": {
  "union_result": {
   "using_temporary_table": true,
   "select_id": 3,
   "table_name": "<union1,2>",
   "access_type": "ALL",
   "query_specifications": [
    {
     "dependent": false,
     "cacheable": true,
     "query_block": {
      "select_id": 1,
      "cost_info": {
       "query_cost": "515.02"
      },
      "table": {
       "table_name": "customers",
       "access_type": "index",
       "key": "idx_customers_country",
       "used_key_parts": [
        "country"
       ],
       "key_length": "9",
       "rows_examined_per_scan": 4898,
       "rows_produced_per_join": 4898,
       "filtered": "100.00",
       "using_index": true,
       "cost_info": {
        "read_cost": "25.22",
        "eval_cost": "489.80",
        "prefix_cost": "515.02",
        "data_read_per_join": "9M"
       },
       "used_columns": [
        "id"
       ]
      }
     }
    },
    {
     "dependent": false,
     "cacheable": true,
     "query_block": {
      "select_id": 2,
      "cost_info": {
       "query_cost": "20.25"
      },
      "table": {
       "table_name": "products",
       "access_type": "index",
       "key": "uq_products_sku",
       "used_key_parts": [
        "sku"
       ],
       "key_length": "130",
       "rows_examined_per_scan": 200,
       "rows_produced_per_join": 200,
       "filtered": "100.00",
       "using_index": true,
       "cost_info": {
        "read_cost": "0.25",
        "eval_cost": "20.00",
        "prefix_cost": "20.25",
        "data_read_per_join": "228K"
       },
       "used_columns": [
        "id"
       ]
      }
     }
    }
   ]
  }
 }
}
"""#
    static let window = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "59.67"
  },
  "windowing": {
   "windows": [
    {
     "name": "<unnamed window>",
     "using_filesort": true,
     "filesort_key": [
      "`customer_id`",
      "`placed_at`"
     ],
     "functions": [
      "row_number"
     ]
    }
   ],
   "cost_info": {
    "sort_cost": "49.00"
   },
   "table": {
    "table_name": "orders",
    "access_type": "range",
    "possible_keys": [
     "PRIMARY",
     "idx_orders_customer"
    ],
    "key": "PRIMARY",
    "used_key_parts": [
     "id"
    ],
    "key_length": "8",
    "rows_examined_per_scan": 49,
    "rows_produced_per_join": 49,
    "filtered": "100.00",
    "cost_info": {
     "read_cost": "5.77",
     "eval_cost": "4.90",
     "prefix_cost": "10.67",
     "data_read_per_join": "2K"
    },
    "used_columns": [
     "id",
     "customer_id",
     "placed_at"
    ],
    "attached_condition": "(`dataarm_shop`.`orders`.`id` < 50)"
   }
  }
 }
}
"""#
    static let insert = #"""
{
 "query_block": {
  "select_id": 1,
  "message": "Impossible WHERE"
 }
}
"""#
    static let update = #"""
{
 "query_block": {
  "select_id": 1,
  "table": {
   "update": true,
   "table_name": "orders",
   "access_type": "range",
   "possible_keys": [
    "PRIMARY"
   ],
   "key": "PRIMARY",
   "used_key_parts": [
    "id"
   ],
   "key_length": "8",
   "ref": [
    "const"
   ],
   "rows_examined_per_scan": 1,
   "filtered": "100.00",
   "attached_condition": "(`dataarm_shop`.`orders`.`id` = 5)"
  }
 }
}
"""#
    static let delete = #"""
{
 "query_block": {
  "select_id": 1,
  "table": {
   "delete": true,
   "table_name": "orders",
   "access_type": "ALL",
   "rows_examined_per_scan": 299107,
   "filtered": "100.00",
   "attached_condition": "(`dataarm_shop`.`orders`.`status` = 'X')"
  }
 }
}
"""#
    static let impossible = #"""
{
 "query_block": {
  "select_id": 1,
  "message": "Impossible WHERE"
 }
}
"""#
    static let analyze = #"""
-> Sort: c.id  (actual time=0.655..0.657 rows=99 loops=1)
    -> Stream results  (cost=127 rows=99) (actual time=0.0405..0.249 rows=99 loops=1)
        -> Nested loop inner join  (cost=127 rows=99) (actual time=0.0397..0.241 rows=99 loops=1)
            -> Filter: (o.id < 100)  (cost=20.7 rows=99) (actual time=0.0244..0.035 rows=99 loops=1)
                -> Index range scan on o using PRIMARY over (id < 100)  (cost=20.7 rows=99) (actual time=0.0233..0.0296 rows=99 loops=1)
            -> Single-row covering index lookup on c using PRIMARY (id=o.customer_id)  (cost=0.971 rows=1) (actual time=0.00197..0.00199 rows=1 loops=99)
"""#
    static let noIndexJoin = #"""
{
 "query_block": {
  "select_id": 1,
  "cost_info": {
   "query_cost": "828.53"
  },
  "nested_loop": [
   {
    "table": {
     "table_name": "a",
     "access_type": "range",
     "possible_keys": [
      "PRIMARY"
     ],
     "key": "PRIMARY",
     "used_key_parts": [
      "id"
     ],
     "key_length": "4",
     "rows_examined_per_scan": 90,
     "rows_produced_per_join": 90,
     "filtered": "100.00",
     "cost_info": {
      "read_cost": "9.28",
      "eval_cost": "9.00",
      "prefix_cost": "18.28",
      "data_read_per_join": "1K"
     },
     "used_columns": [
      "id",
      "v"
     ],
     "attached_condition": "(`plan_scratch`.`a`.`id` > 0)"
    }
   },
   {
    "table": {
     "table_name": "b",
     "access_type": "ALL",
     "rows_examined_per_scan": 90,
     "rows_produced_per_join": 810,
     "filtered": "10.00",
     "using_join_buffer": "hash join",
     "cost_info": {
      "read_cost": "0.25",
      "eval_cost": "81.00",
      "prefix_cost": "828.53",
      "data_read_per_join": "12K"
     },
     "used_columns": [
      "id",
      "v"
     ],
     "attached_condition": "(`plan_scratch`.`b`.`v` = `plan_scratch`.`a`.`v`)"
    }
   }
  ]
 }
}
"""#
    static let insertSelect = #"""
{
  "query_block": {
    "select_id": 1,
    "cost_info": {
      "query_cost": "27.23"
    },
    "table": {
      "insert": true,
      "table_name": "audit_log",
      "access_type": "ALL"
    },
    "insert_from": {
      "nested_loop": [
        {
          "table": {
            "table_name": "o",
            "access_type": "range",
            "possible_keys": [
              "PRIMARY",
              "idx_orders_customer"
            ],
            "key": "PRIMARY",
            "used_key_parts": [
              "id"
            ],
            "key_length": "8",
            "rows_examined_per_scan": 49,
            "rows_produced_per_join": 49,
            "filtered": "100.00",
            "cost_info": {
              "read_cost": "5.18",
              "eval_cost": "4.90",
              "prefix_cost": "10.08",
              "data_read_per_join": "2K"
            },
            "used_columns": [
              "id",
              "customer_id",
              "placed_at"
            ],
            "attached_condition": "(`dataarm_shop`.`o`.`id` < 50)"
          }
        },
        {
          "table": {
            "table_name": "c",
            "access_type": "eq_ref",
            "possible_keys": [
              "PRIMARY"
            ],
            "key": "PRIMARY",
            "used_key_parts": [
              "id"
            ],
            "key_length": "8",
            "ref": [
              "dataarm_shop.o.customer_id"
            ],
            "rows_examined_per_scan": 1,
            "rows_produced_per_join": 49,
            "filtered": "100.00",
            "cost_info": {
              "read_cost": "12.25",
              "eval_cost": "4.90",
              "prefix_cost": "27.23",
              "data_read_per_join": "99K"
            },
            "used_columns": [
              "id",
              "email"
            ]
          }
        }
      ]
    }
  }
}
"""#
}
